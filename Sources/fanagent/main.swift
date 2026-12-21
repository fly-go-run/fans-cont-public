import FanCore
import Foundation
import os

// fanagent: per-user LaunchAgent that runs the automatic control loop.
// Reads sensors directly (no root needed), decides with Controller, and asks the helper for
// short leases that it keeps renewing. If this process dies, the lease lapses and macOS takes over.

let logger = Logger(subsystem: Identity.bundleID, category: "agent")
let queue = DispatchQueue(label: "\(Identity.agentID).loop")
let powerQueue = DispatchQueue(label: "\(Identity.agentID).power")

/// Lease length and how often it is renewed when the targets don't change.
let leaseTTL: TimeInterval = 15
let renewEvery: TimeInterval = 5
/// After the helper refuses (cooldown, conflict), wait this long before asking again.
let retryAfterError: TimeInterval = 30
/// A system that hasn't woken up this long after saying it would sleep is treated as awake (lost notification).
let sleepTimeout: TimeInterval = 120
/// When the firmware keeps taking a fan back even after we retook it, leave the fans to macOS this long.
let firmwareBackoff: TimeInterval = 600

final class Agent: @unchecked Sendable {
  // Everything below is touched only on `queue`.
  private let hardware: SMCFanHardware
  private let helper = HelperClient(client: Identity.agentClient)
  private let controller = Controller()

  private var config = AgentConfig.load()
  private var configStamp: Date?
  private var holding = false
  private var lastSent: (targets: [FanTarget], at: Date)?
  private var blockedUntil: Date?
  private var mode: AgentState.Mode = .system
  private var lastLevel: Int?
  private var stateGate = StateWriteGate()
  private var strays = StrayFanCleanup()
  private var lastOwnRelease: Date?

  // Battery: the controller gets `BatteryBias.effective`, so on battery everything shifts toward quiet.
  private var powerSource = PowerSourcePoller()
  private var onBattery: Bool?
  // Thermal protection of the helper, and fans that don't spin although we hold them.
  private var protection = ProtectionTracker()
  private var faults = FanFaultDetector()
  // Sleep and wake. `sleeping` is set by the power notification and stops the loop from re-taking the
  // fans right after the helper handed them back for sleep.
  private var wake = WakeTracker()
  private var sleeping = false
  private var sleepStarted: Date?
  /// A sleep event was recorded for this sleep, so the wake gets one too (maintenance dark wakes while
  /// we hold nothing aren't worth a line each).
  private var sleepLogged = false
  /// Set while backing off because the firmware keeps taking the fans back. The fan fault stays in
  /// state.json for as long as that lasts, although we hold nothing.
  private var firmwareBackoffUntil: Date?
  /// What the last state.json carried besides mode/level/temperature; a change is written right away.
  private var lastExtras: Extras?

  private struct Extras: Equatable {
    var onBattery: Bool?
    var cooldownUntil: Date?
    var fanFault: [Int]
  }

  /// Rules mode ignores both the preference and "quieter on battery": the steps say it all.
  private var effectiveBias: Double {
    BatteryBias.effective(config.bias, onBattery: onBattery ?? false, enabled: config.quieterOnBattery)
  }

  init(hardware: SMCFanHardware) {
    self.hardware = hardware
    configStamp = Self.stamp(AgentFiles.config)
  }

  func start() {
    AgentFiles.append(AgentEvent(at: Date(), kind: .start, detail: "agent started", bias: config.bias))
    logger.notice("agent started, auto=\(self.config.auto) bias=\(self.config.bias)")
  }

  func stop() {
    if holding {
      _ = try? helper.release()
      holding = false
    }
    writeState(AgentState(
      updatedAt: Date(), mode: .off, reason: "agent stopped", temperature: nil, trend: nil,
      level: nil, targets: nil, bias: config.bias, pid: getpid()), force: true)
    AgentFiles.append(AgentEvent(at: Date(), kind: .stop, detail: "agent stopped"))
  }

  func tick() {
    let now = Date()
    // A tick can block for seconds talking to the helper, so the gap is measured from the end of the last one.
    defer { wake.tickEnded(now: Date()) }
    if let gap = wake.tickStarted(now: now) {
      didWake(reason: "no ticks for \(Int(gap))s")
    }
    if sleeping, now.timeIntervalSince(sleepStarted ?? now) > sleepTimeout {
      didWake(reason: "still marked asleep after \(Int(sleepTimeout))s")
    }
    guard !sleeping else { return }

    if let until = firmwareBackoffUntil, now >= until { endFirmwareBackoff(now) }
    reloadConfigIfChanged(now)
    releaseOverrideBlockIfEnded(now)
    refreshPowerSource(now)

    guard config.auto else {
      if holding { releaseFans(now, detail: "auto turned off") }
      else if strays.shouldLookWhileOff(now: now), let fans = try? hardware.readFans() {
        // Nothing steers fans a departed program left in manual mode, and with this off we wouldn't otherwise look.
        handBackLeftovers(now, fans: fans)
      }
      endFirmwareBackoff(now)
      controller.disengage()
      publish(now, mode: .off, reason: "automatic control is off — fans are with macOS", output: nil)
      return
    }

    let fans: [FanState]
    do {
      fans = try hardware.readFans()
    } catch {
      if holding { releaseFans(now, detail: "can't read fans") }
      publish(now, mode: .error, reason: "can't read fans: \(error.localizedDescription)", output: nil)
      return
    }

    if wake.isSettling(now: now) {
      publish(now, mode: .system, reason: "just woke up — waiting for fresh readings", output: nil)
      return
    }

    if !holding {
      handBackLeftovers(now, fans: fans)
    }

    let output = controller.step(ControlInput(
      time: now, temperature: hardware.hotspot()?.value, fans: fans, bias: effectiveBias, rules: config.activeRules))

    guard let targets = output.targets else {
      if holding { releaseFans(now, detail: output.reason) }
      publish(now, mode: .system, reason: output.reason, output: output)
      return
    }

    if let blockedUntil, now < blockedUntil {
      controller.disengage()
      publish(now, mode: mode == .override ? .override : .error, reason: lastBlockedReason, output: output)
      return
    }

    if holding {
      let observation = faults.observe(now: now, targets: targets, fans: fans)
      recordFaults(now, observation, fans: fans, targets: targets)
      if !observation.lostToFirmware.isEmpty {
        // Retaking didn't hold. Every renewal would start another fight with the firmware (and the helper's
        // own reclaim check would release again), so stop for a while; the fault stays visible meanwhile.
        let fanList = observation.lostToFirmware.map(String.init).joined(separator: ", ")
        releaseFans(now, detail: "fan \(fanList) keeps being taken back by the firmware — leaving the fans to macOS")
        let until = now.addingTimeInterval(firmwareBackoff)
        firmwareBackoffUntil = until
        block(
          now, mode: .error, until: until,
          reason: "the firmware took back control of fan \(fanList) — fans are with macOS, trying again at \(Self.clock(until))",
          kind: .error)
        return
      }
      if !observation.retake.isEmpty {
        // Firmware took the fans back and parked them. Hand them over cleanly; the apply below unlocks again.
        releaseFans(now, detail: "fan \(observation.retake.map(String.init).joined(separator: ", ")) stopped and left manual mode — taking control again")
      }
    }

    guard needsSend(targets, now) else {
      publish(now, mode: .holding, reason: output.reason, output: output)
      return
    }

    do {
      let response = try helper.apply(targets, ttl: leaseTTL)
      if response.ok {
        if !holding {
          AgentFiles.append(AgentEvent(at: now, kind: .engage, detail: output.reason, temperature: output.temperature, level: output.level, bias: config.bias))
        }
        holding = true
        lastSent = (targets, now)
        blockedUntil = nil
        blockedByOverride = false
        publish(now, mode: .holding, reason: output.reason, output: output)
      } else if let lease = response.lease, lease.client != Identity.agentClient {
        block(
          now, mode: .override, until: lease.expiresAt, reason: "manual override by \(lease.client) — waiting for it to end",
          kind: .override, recheck: ManualOverride.recheckInterval(forClient: lease.client), holder: lease.client)
      } else if response.cooldownUntil != nil {
        blockForProtection(now, response, temperature: output.temperature)
      } else {
        block(now, mode: .error, until: now.addingTimeInterval(retryAfterError), reason: "helper refused: \(response.error ?? "unknown")", kind: .error)
      }
    } catch {
      block(now, mode: .error, until: now.addingTimeInterval(retryAfterError), reason: error.localizedDescription, kind: .error)
    }
  }

  // MARK: helpers

  private var lastBlockedReason = ""
  /// The current block is waiting for a manual override to end (not a refusal that is retried on a timer).
  private var blockedByOverride = false
  private var lastOverrideCheck = Date.distantPast
  /// How often to ask whether the manual lease is still there: quick for the settings window's preview, which ends early.
  private var overrideRecheck = ManualOverride.recheckInterval
  /// Whose lease the current override block waits for.
  private var overrideClient: String?

  /// The override's lease can end long before its original expiry (the user ended it early), so while
  /// waiting, ask the helper every few seconds and resume as soon as the lease is gone.
  private func releaseOverrideBlockIfEnded(_ now: Date) {
    guard blockedByOverride, let until = blockedUntil, now < until,
      now.timeIntervalSince(lastOverrideCheck) >= overrideRecheck
    else { return }
    lastOverrideCheck = now
    guard let response = try? helper.status(timeout: 3) else { return }
    if !ManualOverride.isActive(lease: response.lease, now: now) {
      blockedUntil = nil
      blockedByOverride = false
      AgentFiles.append(AgentEvent(at: now, kind: .override, detail: "manual override ended", bias: config.bias))
    }
  }

  /// The helper's hard protection handed the fans back and refuses leases until `cooldownUntil`.
  /// One `protection` event per cooldown, however often we ask again.
  private func blockForProtection(_ now: Date, _ response: HelperResponse, temperature: Double?) {
    let isNew = protection.observe(cooldownUntil: response.cooldownUntil, now: now)
    guard let until = protection.active(now: now) else {
      block(now, mode: .error, until: now.addingTimeInterval(retryAfterError), reason: "helper refused: \(response.error ?? "unknown")", kind: .error)
      return
    }
    if isNew {
      let hot = response.lastRelease?.reason == .protection ? response.lastRelease?.detail.map { " (\($0))" } ?? "" : ""
      AgentFiles.append(AgentEvent(
        at: now, kind: .protection, detail: "thermal protection\(hot): fans are with macOS until \(Self.clock(until))",
        temperature: temperature, bias: config.bias))
    }
    // Ask again when the cooldown ends, but no later than the usual retry. The event is already recorded.
    block(
      now, mode: .error, until: min(now.addingTimeInterval(retryAfterError), until.addingTimeInterval(1)),
      reason: "thermal protection: fans are with macOS until \(Self.clock(until))", kind: .error, record: false)
  }

  private func block(
    _ now: Date, mode: AgentState.Mode, until: Date, reason: String, kind: AgentEvent.Kind, record: Bool = true,
    recheck: TimeInterval = ManualOverride.recheckInterval, holder: String? = nil
  ) {
    holding = false
    lastSent = nil
    controller.disengage()
    if record, self.mode != mode || lastBlockedReason != reason {
      AgentFiles.append(AgentEvent(at: now, kind: kind, detail: reason, bias: config.bias))
      logger.notice("\(reason, privacy: .public)")
    }
    blockedUntil = until
    blockedByOverride = mode == .override
    overrideRecheck = recheck
    overrideClient = holder
    lastOverrideCheck = now
    lastBlockedReason = reason
    publish(now, mode: mode, reason: reason, output: nil)
  }

  private func needsSend(_ targets: [FanTarget], _ now: Date) -> Bool {
    guard holding, let lastSent else { return true }
    if now.timeIntervalSince(lastSent.at) >= renewEvery { return true }
    return zip(targets, lastSent.targets).contains { abs($0.rpm - $1.rpm) >= 1 } || targets.count != lastSent.targets.count
  }

  /// Fans left in manual mode by a program that has quit (only its background component remains): give them back
  /// to macOS. The helper does the work and refuses if someone else's manual setting is in place.
  private func handBackLeftovers(_ now: Date, fans: [FanState]) {
    guard let name = strays.check(
      now: now, fans: fans, holding: holding, manualHold: blockedByOverride, lastOwnRelease: lastOwnRelease,
      processes: { ConflictScanner.scanAll() })
    else { return }
    // A manual setting of the user's own (`fan set`, full speed) holds the fans too, and isn't ours to end.
    guard (try? helper.status(timeout: 3))?.lease == nil else { return }
    let detail = "fans were left in manual mode by \(name) — handed back to macOS"
    let handedBack = (try? helper.release())?.ok ?? false
    AgentFiles.append(AgentEvent(at: now, kind: .release, detail: handedBack ? detail : detail + " (release failed, the helper retries)", bias: config.bias))
    logger.notice("\(detail, privacy: .public)")
  }

  private func releaseFans(_ now: Date, detail: String) {
    lastOwnRelease = now
    _ = try? helper.release()
    holding = false
    lastSent = nil
    AgentFiles.append(AgentEvent(at: now, kind: .release, detail: detail, bias: config.bias))
  }

  private func reloadConfigIfChanged(_ now: Date) {
    let stamp = Self.stamp(AgentFiles.config)
    guard stamp != configStamp else { return }
    configStamp = stamp
    let next = AgentConfig.load()
    guard next != config else { return }
    AgentFiles.append(AgentEvent(
      at: now, kind: .config,
      detail: "auto=\(next.auto) bias=\(String(format: "%+.2f", next.bias)) quieterOnBattery=\(next.quieterOnBattery) mode=\(next.mode.rawValue)"
        + (next.activeRules.map { " rules=\(RuleSet.text($0))" } ?? ""),
      bias: next.bias))
    config = next
    blockedUntil = nil
    blockedByOverride = false
    endFirmwareBackoff(now)
  }

  private func endFirmwareBackoff(_ now: Date) {
    guard firmwareBackoffUntil != nil else { return }
    firmwareBackoffUntil = nil
    recordFaults(now, faults.reset(), fans: [], targets: [])
  }

  private func publish(_ now: Date, mode: AgentState.Mode, reason: String, output: ControlOutput?) {
    if output?.level != lastLevel, let level = output?.level, let previous = lastLevel, mode == .holding {
      AgentFiles.append(AgentEvent(
        at: now, kind: .level, detail: "\(config.activeRules == nil ? "level" : "rule") \(previous) → \(level)",
        temperature: output?.temperature, level: level, bias: config.bias))
    }
    lastLevel = mode == .holding ? output?.level : nil
    self.mode = mode
    // Fan faults only mean something while we hold the fans.
    if mode != .holding, firmwareBackoffUntil == nil {
      recordFaults(now, faults.reset(), fans: [], targets: [])
    }
    let effective = config.activeRules == nil ? effectiveBias : config.bias
    let extras = Extras(onBattery: onBattery, cooldownUntil: protection.active(now: now), fanFault: faults.faultyFans)
    writeState(AgentState(
      updatedAt: now, mode: mode, reason: reason, temperature: output?.temperature.map(round1),
      trend: output?.trend.map(round1), level: mode == .holding ? output?.level : nil,
      targets: mode == .holding ? output?.targets : nil, bias: config.bias, pid: getpid(),
      effectiveBias: effective == config.bias ? nil : effective, onBattery: extras.onBattery,
      cooldownUntil: extras.cooldownUntil, fanFault: extras.fanFault.isEmpty ? nil : extras.fanFault,
      adjust: config.activeRules == nil ? nil : .rules, rule: mode == .holding ? output?.rule : nil,
      overrideClient: mode == .override ? overrideClient : nil),
      force: extras != lastExtras)
    lastExtras = extras
  }

  // MARK: battery, faults, sleep

  private func refreshPowerSource(_ now: Date) {
    guard let reading = powerSource.onBattery(now: now), reading != onBattery else { return }
    let first = onBattery == nil
    onBattery = reading
    guard !first else { return }
    let effective = effectiveBias
    let source = reading ? "on battery" : "on AC power"
    let note = reading && !config.quieterOnBattery ? " (quieter on battery is off)" : ""
    AgentFiles.append(AgentEvent(
      at: now, kind: .config, detail: "\(source)\(note) → effective bias \(String(format: "%+.2f", effective))", bias: config.bias))
    logger.notice("\(source, privacy: .public), effective bias \(effective)")
  }

  private func recordFaults(_ now: Date, _ observation: FanFaultDetector.Observation, fans: [FanState], targets: [FanTarget]) {
    for index in observation.appeared {
      let asked = targets.first { $0.fan == index }.map { " while asking for \(Int($0.rpm)) rpm" } ?? ""
      let actual = fans.first { $0.index == index }.map { "\(Int($0.actualRPM)) rpm" } ?? "no rotation"
      let detail = "fan \(index) not spinning: reads \(actual)\(asked)"
      AgentFiles.append(AgentEvent(at: now, kind: .fault, detail: detail, bias: config.bias))
      logger.error("\(detail, privacy: .public)")
    }
    for index in observation.cleared {
      let detail = fans.first { $0.index == index }.map { "fan \(index) spinning again (\(Int($0.actualRPM)) rpm)" }
        ?? "fan \(index) fault cleared (fans released)"
      AgentFiles.append(AgentEvent(at: now, kind: .fault, detail: detail, bias: config.bias))
    }
  }

  /// The system is going to sleep. Runs inside the power notification, which must be answered quickly,
  /// so no helper calls here: the helper hands the fans back by itself.
  func willSleep() {
    let now = Date()
    sleeping = true
    sleepStarted = now
    sleepLogged = holding
    if holding {
      AgentFiles.append(AgentEvent(at: now, kind: .sleep, detail: "going to sleep — the helper hands the fans back", bias: config.bias))
    }
    holding = false
    lastSent = nil
    publish(now, mode: .system, reason: "going to sleep — fans are with macOS", output: nil)
  }

  /// Woke up (power notification, or a long gap between ticks as a fallback). Whatever we knew before
  /// the sleep is stale: the helper let go of the fans, the temperature history is old, and leftover state
  /// would make the first steps after waking jump.
  func didWake(reason: String? = nil) {
    let now = Date()
    guard wake.didWake(now: now) || sleeping else { return }
    let slept = sleepStarted.map { now.timeIntervalSince($0) }
    let wasHolding = holding
    sleeping = false
    sleepStarted = nil
    holding = false
    lastSent = nil
    blockedUntil = nil
    blockedByOverride = false
    endFirmwareBackoff(now)
    controller.reset()
    powerSource.invalidate()
    // Found out by a gap, not a notification: only worth a line if we lost the fans because of it.
    if sleepLogged || (reason != nil && wasHolding) {
      let after = slept.map { " after \(Self.duration($0))" } ?? ""
      let note = reason.map { " (\($0))" } ?? ""
      AgentFiles.append(AgentEvent(at: now, kind: .wake, detail: "woke up\(after)\(note) — waiting for fresh readings", bias: config.bias))
    }
    sleepLogged = false
  }

  private static func clock(_ date: Date) -> String {
    date.formatted(date: .omitted, time: .standard)
  }

  private static func duration(_ seconds: TimeInterval) -> String {
    seconds < 90 ? "\(Int(seconds))s" : "\(Int((seconds / 60).rounded()))m"
  }

  private func writeState(_ state: AgentState, force: Bool) {
    guard stateGate.shouldWrite(state, force: force) else { return }
    try? AgentFiles.write(state, to: AgentFiles.state)
  }

  private static func stamp(_ url: URL) -> Date? {
    (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
  }
}

private func round1(_ value: Double) -> Double {
  (value * 10).rounded() / 10
}

/// Not on the main actor: the timer and signal handlers run on `queue`, and Swift 6 traps if
/// closures created in main-actor top-level code run anywhere else.
func runAgent() -> Never {
  let smc: SMC
  do {
    smc = try SMC()
  } catch {
    logger.fault("cannot open SMC: \(error.localizedDescription, privacy: .public)")
    exit(1)
  }

  let agent = Agent(hardware: SMCFanHardware(smc: smc))
  queue.sync { agent.start() }

  // Sleep and wake come from the same notification the helper uses; a long gap between ticks is the fallback.
  // The notifications arrive on their own queue and are answered at once; the agent's bookkeeping is handed
  // to the loop queue, in order. A tick stuck waiting for the helper (up to 20 s) must never delay sleep.
  let power = SystemPowerObserver(queue: powerQueue) { message in
    switch message {
    case .willSleep: queue.async { agent.willSleep() }
    case .didWake: queue.async { agent.didWake() }
    case .canSleep: break
    }
  }
  if !power.start() {
    logger.error("IORegisterForSystemPower failed; relying on tick gaps to notice sleep")
  }

  let timer = DispatchSource.makeTimerSource(queue: queue)
  timer.schedule(deadline: .now(), repeating: 1, leeway: .milliseconds(200))
  timer.setEventHandler { agent.tick() }
  timer.resume()

  var signalSources: [DispatchSourceSignal] = []
  for sig in [SIGTERM, SIGINT, SIGHUP] {
    signal(sig, SIG_IGN)
    let source = DispatchSource.makeSignalSource(signal: sig, queue: queue)
    source.setEventHandler {
      agent.stop()
      exit(0)
    }
    source.resume()
    signalSources.append(source)
  }

  withExtendedLifetime((timer, signalSources, power)) {
    dispatchMain()
  }
}

runAgent()
