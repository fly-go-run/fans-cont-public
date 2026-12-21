import Foundation

/// Persists "we currently hold the fans" so a restarted helper can hand them back.
public protocol LeaseMarker: AnyObject {
  var exists: Bool { get }
  func write(_ lease: Lease)
  func remove()
}

public final class FileLeaseMarker: LeaseMarker {
  private let url: URL

  public init(url: URL) {
    self.url = url
  }

  public var exists: Bool {
    FileManager.default.fileExists(atPath: url.path)
  }

  public func write(_ lease: Lease) {
    try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try? IPCCoding.encoder().encode(lease).write(to: url, options: .atomic)
  }

  public func remove() {
    try? FileManager.default.removeItem(at: url)
  }
}

/// The helper's whole policy: leases, watchdog, hard protection, conflict checks.
/// Not thread-safe; the host calls it from one serial queue.
public final class HelperCore {
  public struct Config: Sendable {
    /// Release when the hottest die sensor reaches this, for `hotTicksRequired` ticks in a row.
    /// M3 Pro under macOS's own control routinely peaks at 100–107°C on the hottest sensor,
    /// so the limit sits above that and must hold for several seconds.
    public var hotLimit = 108.0
    public var hotTicksRequired = 5
    /// After a protection release, refuse new leases for this long.
    public var cooldown: TimeInterval = 60
    public var ttlRange: ClosedRange<TimeInterval> = 2...(4 * 3600)
    /// Mode reads stay at system for a few seconds after an unlock; don't call that a reclaim.
    public var reclaimGrace: TimeInterval = 15
    /// After waking, wait this long (readings need a moment) before looking for fans nobody holds.
    public var wakeCheckDelay: TimeInterval = 3
    /// If that check can't finish (SMC read or release failed, or a fan's mode is unreadable), try again this often.
    /// It never gives up (the helper must not exit with fans left in manual mode), but after `wakeCheckLimit`
    /// it slows down to `wakeCheckSlowRetry`.
    public var wakeCheckRetry: TimeInterval = 3
    public var wakeCheckLimit: TimeInterval = 60
    public var wakeCheckSlowRetry: TimeInterval = 30
    /// Somebody else writing the fans' target speed while we hold them (any program, known or not): after our own
    /// write has had `rewriteGrace` to show up (reads can lag a write by up to ~5 s, see DESIGN.md §2), and not
    /// during the unlock period covered by `reclaimGrace`, a target further than `rewriteTolerance` rpm from what we set,
    /// for `rewriteTicksRequired` checks in a row, means another program is steering. Give the fans back and
    /// refuse that client for `rewriteHoldOff`, so the two don't fight.
    public var rewriteGrace: TimeInterval = 6
    public var rewriteTolerance = 150.0
    public var rewriteTicksRequired = 3
    public var rewriteHoldOff: TimeInterval = 60

    public init() {}
  }

  public static let version = "0.1.0"

  public let config: Config
  public private(set) var lease: Lease?
  public private(set) var cooldownUntil: Date?
  public private(set) var lastRelease: ReleaseEvent?
  public private(set) var lastActivity: Date

  private let hardware: FanHardware
  private let marker: LeaseMarker
  /// Every other fan program process that is running, apps and background components (`ConflictScanner.scanAll`).
  private let conflicts: () -> [ConflictingProcess]
  private let now: () -> Date
  private let log: (String) -> Void
  private var hotTicks = 0
  private var rewriteTicks = 0
  /// When we last wrote each fan's target, and when we last had to unlock manual mode: both start a grace period
  /// in which reads may still show the old values.
  private var lastWrite: [Int: Date] = [:]
  private var unlockedAt = Date.distantPast
  private var holdOff: (client: String, until: Date)?
  /// The pending cleanup of fans nobody holds (after waking, or after a release that failed): next attempt, and
  /// when to switch to the slow retry rate.
  private var cleanup: (due: Date, slowFrom: Date)?

  public init(
    hardware: FanHardware,
    marker: LeaseMarker,
    config: Config = Config(),
    conflicts: @escaping () -> [ConflictingProcess] = { ConflictScanner.scanAll() },
    now: @escaping () -> Date = Date.init,
    log: @escaping (String) -> Void = { _ in }
  ) {
    self.hardware = hardware
    self.marker = marker
    self.config = config
    self.conflicts = conflicts
    self.now = now
    self.log = log
    self.lastActivity = now()
  }

  /// Call once at launch. If the previous helper died holding the fans, give them back.
  public func start() {
    guard marker.exists else { return }
    if !otherHolders().isEmpty {
      // Another program has the fans by now; taking its control away would be worse than leaving ours behind.
      marker.remove()
      log("found lease marker from a previous run, but another fan program is running; leaving the fans")
      return
    }
    log("found lease marker from a previous run; releasing fans")
    release(.recovered, detail: "previous helper exited while holding the fans")
  }

  public func handle(_ request: HelperRequest) -> HelperResponse {
    lastActivity = now()
    switch request.op {
    case .status:
      return response()
    case .release, .shutdown:
      // A release that must only end the requester's own lease (cancelling a preview): checked here, together with
      // the release, so a manual setting that took over a moment ago is left alone.
      if request.op == .release, LeasePolicy.releasesOnlyOwn(request), lease?.client != (request.client ?? "unknown") {
        return response()
      }
      // The agent may only drop its own lease, never a manual override.
      if let lease, request.op == .release, request.client == Identity.agentClient, lease.client != Identity.agentClient {
        return response()
      }
      if lease != nil {
        release(.requested, detail: request.client.map { "by \($0)" })
      } else if request.op == .release, hasLeftoverManualFans() {
        // No lease, but an earlier release failed (marker kept) or fans are stuck in manual mode: a repeated
        // release must really try again, and say so if it fails.
        if !release(.requested, detail: request.client.map { "by \($0), retry" }) {
          return response(error: "Release failed: \(lastRelease?.detail ?? "hardware refused").")
        }
      }
      return response()
    case .apply:
      do {
        try apply(request)
        return response()
      } catch {
        return response(error: error.localizedDescription)
      }
    }
  }

  /// Call about once a second while a lease is held.
  public func tick() {
    checkStrayManualAfterWake()
    guard let lease else { return }
    let current = now()

    if current >= lease.expiresAt {
      release(.expired, detail: "client \(lease.client)")
      return
    }

    if let hot = hardware.hotspot(), hot.value >= config.hotLimit {
      hotTicks += 1
      if hotTicks >= config.hotTicksRequired {
        cooldownUntil = current.addingTimeInterval(config.cooldown)
        release(.protection, detail: String(format: "%@ at %.1f°C (limit %.0f°C)", hot.key, hot.value, config.hotLimit))
        return
      }
    } else {
      hotTicks = 0
    }

    let reclaimDue = current.timeIntervalSince(max(lease.acquiredAt, unlockedAt)) > config.reclaimGrace
    // Per fan, so one fan still ramping doesn't hide another program writing a different one.
    let settled = lease.targets.filter { current.timeIntervalSince(lastWrite[$0.fan] ?? .distantPast) > config.rewriteGrace }
    let rewriteDue = reclaimDue && !settled.isEmpty
    guard reclaimDue, let fans = try? hardware.readFans() else { return }
    let held = Set(lease.targets.map(\.fan))

    if reclaimDue, let lost = fans.first(where: { held.contains($0.index) && $0.mode != .manual }) {
      release(.reclaimed, detail: "fan \(lost.index) mode is \(lost.mode?.label ?? "unreadable")")
      return
    }

    // Targets are compared with what we wrote, already clamped to the fan's range. A tick before our own write
    // has had time to show doesn't count either way.
    guard rewriteDue else { return }
    let moved = settled.first { target in
      guard let actual = fans.first(where: { $0.index == target.fan })?.targetRPM else { return false }
      return abs(actual - target.rpm) > config.rewriteTolerance
    }
    guard let moved else {
      rewriteTicks = 0
      return
    }
    rewriteTicks += 1
    if rewriteTicks >= config.rewriteTicksRequired {
      let theirs = fans.first { $0.index == moved.fan }?.targetRPM ?? 0
      holdOff = (lease.client, current.addingTimeInterval(config.rewriteHoldOff))
      release(.reclaimed, detail: "another program is writing fan speeds (fan \(moved.fan) target \(Int(theirs)) rpm, we set \(Int(moved.rpm)))")
    }
  }

  public func willSleep() {
    if lease != nil {
      release(.sleep, detail: nil)
    }
  }

  /// The Mac woke up. Any lease went at sleep, so no fan should be in manual mode now unless another
  /// program owns it. If one is, a few seconds from now (see `checkStrayManualAfterWake`) it is handed back.
  public func didWake() {
    lastActivity = now()
    hotTicks = 0
    let current = now()
    cleanup = (current.addingTimeInterval(config.wakeCheckDelay), current.addingTimeInterval(config.wakeCheckLimit))
  }

  public func terminate() {
    if lease != nil {
      release(.terminated, detail: nil)
    }
  }

  public var isHoldingFans: Bool {
    lease != nil
  }

  /// There is still something to do without a client asking (the cleanup); the host must not exit idle.
  public var hasPendingWork: Bool {
    cleanup != nil
  }

  /// Other programs that may be steering the fans right now: a running app, or a background component we don't
  /// know (it could be doing anything). A known program's component without its app is a leftover and steers
  /// nothing.
  private func otherHolders() -> [ConflictingProcess] {
    conflicts().filter { $0.kind == .app || !$0.isKnown }
  }

  /// With no lease: our marker is still there, or a fan sits in manual mode and nobody else could be steering it
  /// (with another program's app running, those fans are theirs). False when everything is with the system,
  /// so a plain release returns at once.
  private func hasLeftoverManualFans() -> Bool {
    if marker.exists {
      guard !otherHolders().isEmpty else { return true }
      marker.remove()
      log("lease marker dropped: another fan program is running and has the fans now")
      return false
    }
    guard let fans = try? hardware.readFans(), fans.contains(where: { $0.mode == .manual }) else { return false }
    return otherHolders().isEmpty
  }

  /// Hands a failed release another try later, however it came about (the other program's app starting, protection,
  /// expiry, sleep, a failed apply): the marker stays, the lease is gone, so nobody else would ever look at the fans.
  private func scheduleCleanup() {
    guard cleanup == nil else { return }
    let current = now()
    cleanup = (current.addingTimeInterval(config.wakeCheckRetry), current.addingTimeInterval(config.wakeCheckLimit))
  }

  /// Fans left in manual mode with no lease are ours to clean up, e.g. when the release before sleep failed:
  /// nobody is steering them, and they may sit at a fixed speed. Fans in manual mode while another fan
  /// program's app is running (or an unknown component) are theirs, and stay alone (the apply path refuses to
  /// fight over them too).
  /// Reading the SMC or releasing can fail right after waking, and a fan's mode can be unreadable, so the
  /// check repeats until it has succeeded or there was nothing to do (a lease, no manual fan, another
  /// program in charge). Retries slow down after `wakeCheckLimit` but never stop, and `hasPendingWork`
  /// keeps the host from exiting meanwhile.
  private func checkStrayManualAfterWake() {
    guard let check = cleanup, now() >= check.due else { return }
    let current = now()
    if lease != nil {
      cleanup = nil
      return
    }
    let retry = { [self] in
      let wait = current >= check.slowFrom ? config.wakeCheckSlowRetry : config.wakeCheckRetry
      cleanup = (current.addingTimeInterval(wait), check.slowFrom)
    }
    guard let fans = try? hardware.readFans(), fans.allSatisfy({ $0.mode != nil }) else {
      retry()
      return
    }
    guard fans.contains(where: { $0.mode == .manual }) else {
      cleanup = nil
      return
    }
    if !otherHolders().isEmpty {
      // Whatever we left behind is theirs now: releasing again would take the fans from the program steering them.
      cleanup = nil
      if marker.exists { marker.remove() }
      log("fans are in manual mode with no lease, but another fan program is running; leaving them")
      return
    }
    if release(.recovered, detail: "fans were still in manual mode after wake with no lease") {
      cleanup = nil
    } else {
      retry()
    }
  }

  private func apply(_ request: HelperRequest) throws {
    let current = now()
    if let cooldownUntil, current < cooldownUntil {
      throw FanControlError.invalid(
        "Thermal protection cooldown active for \(Int(cooldownUntil.timeIntervalSince(current).rounded(.up)))s more."
      )
    }

    guard let requested = request.targets, !requested.isEmpty else {
      throw FanControlError.invalid("apply needs at least one fan target.")
    }
    let indexes = requested.map(\.fan)
    guard Set(indexes).count == indexes.count else {
      throw FanControlError.invalid("Each fan may appear only once.")
    }
    guard let ttl = request.ttlSeconds, config.ttlRange.contains(ttl) else {
      throw FanControlError.invalid(
        "ttlSeconds must be between \(Int(config.ttlRange.lowerBound)) and \(Int(config.ttlRange.upperBound))."
      )
    }

    let found = conflicts()
    if let holdOff, current < holdOff.until, holdOff.client == (request.client ?? "unknown") {
      throw FanControlError.invalid(
        "Another program was writing fan speeds; holding off for \(Int(holdOff.until.timeIntervalSince(current).rounded(.up)))s more.")
    }
    let others = found.filter { $0.kind == .app }
    guard others.isEmpty else {
      // Checked on every renewal too: if the other program's app starts while the holder is renewing, give the
      // fans back right away instead of letting the lease run out (up to its whole TTL) next to the newcomer.
      // Someone else's request doesn't end a lease it doesn't own.
      if let lease, lease.client == (request.client ?? "unknown") {
        release(.reclaimed, detail: "\(others[0].displayName) started")
      }
      throw FanControlError.invalid(
        "Another fan controller is running: \(others.map { "\($0.name) (pid \($0.pid))" }.joined(separator: ", ")). Quit it first."
      )
    }

    // Min/max come from the SMC on every request, never from the client.
    let fans = try hardware.readFans()
    let byIndex = Dictionary(uniqueKeysWithValues: fans.map { ($0.index, $0) })
    var targets = try requested.map { target -> FanTarget in
      guard let fan = byIndex[target.fan] else {
        throw FanControlError.fanNotFound(target.fan)
      }
      guard target.rpm.isFinite else {
        throw FanControlError.invalid("Target RPM for fan \(target.fan) is not a number.")
      }
      return FanTarget(fan: target.fan, rpm: fan.clamp(target.rpm).rounded())
    }

    // Right after our own release the mode still reads manual for a few seconds; that's not a conflict.
    let releasedRecently = lastRelease.map { current.timeIntervalSince($0.at) < config.reclaimGrace } ?? false
    // Only a known program's leftover component is around (no app, nothing unknown): nobody is steering them,
    // taking over sets manual mode anyway.
    let onlyLeftovers = !found.isEmpty && found.allSatisfy { $0.kind == .helper && $0.isKnown }
    if lease == nil, !releasedRecently, !onlyLeftovers, fans.contains(where: { $0.mode == .manual }) {
      throw FanControlError.invalid("Fans are already in manual mode under another program's control.")
    }

    let client = request.client ?? "unknown"
    if let lease, client == Identity.agentClient, lease.client != Identity.agentClient {
      throw FanControlError.invalid("Manual override by \(lease.client) is active for \(Int(lease.expiresAt.timeIntervalSince(current)))s more.")
    }
    // A preview doesn't take over from a manual or full-speed lease, and doesn't go below the agent's speeds.
    if let lease, lease.expiresAt > current {
      guard LeasePolicy.mayTakeOver(client: client, from: lease.client) else {
        throw FanControlError.invalid("A manual setting by \(lease.client) is active for \(Int(lease.expiresAt.timeIntervalSince(current)))s more; no preview.")
      }
      if lease.client == Identity.agentClient, LeasePolicy.floorsAtAgentLease(client: client) {
        targets = RulePreview.raised(targets, toAtLeast: lease.targets)
      }
    }

    var newLease = Lease(
      client: client,
      targets: targets,
      acquiredAt: lease?.acquiredAt ?? current,
      expiresAt: current.addingTimeInterval(ttl)
    )

    // Write the marker before touching the hardware, so a crash mid-unlock still gets cleaned up.
    marker.write(newLease)
    // A renewal with the same targets doesn't write them again: the write would cover up another program
    // writing the same keys (see the rewrite check in `tick`), and our own value is already there.
    // If a fan left manual mode meanwhile, takeManual unlocks it again and the targets must follow.
    let heldFans = Set(targets.map(\.fan))
    let stillManual = (try? hardware.readFans())?.allSatisfy { !heldFans.contains($0.index) || $0.mode == .manual } ?? false
    let previous = lease.flatMap { $0.client == client ? $0.targets : nil } ?? []
    let toWrite = targets.filter { target in !stillManual || !previous.contains(target) }
    do {
      try hardware.takeManual(targets.map(\.fan))
      for target in toWrite {
        try hardware.writeTarget(fan: target.fan, rpm: target.rpm)
      }
    } catch {
      log("apply failed, releasing: \(error.localizedDescription)")
      lease = newLease
      release(.failed, detail: error.localizedDescription)
      throw error
    }

    // The TTL counts from when the fans were really taken (unlocking can take several seconds), so a short lease
    // isn't half used up, or already over, when the answer goes back.
    let finished = now()
    newLease = Lease(client: client, targets: targets, acquiredAt: newLease.acquiredAt, expiresAt: finished.addingTimeInterval(ttl))
    marker.write(newLease)
    if lease == nil {
      log("lease acquired by \(newLease.client): \(targets.map { "fan\($0.fan)=\(Int($0.rpm))" }.joined(separator: " ")) ttl=\(Int(ttl))s")
    }
    lease = newLease
    if !stillManual { unlockedAt = finished }
    for target in toWrite { lastWrite[target.fan] = finished }
    hotTicks = 0
  }

  /// false if the hardware refused (the marker stays so a later attempt can retry).
  @discardableResult
  private func release(_ reason: ReleaseEvent.Reason, detail: String?) -> Bool {
    var detail = detail
    var succeeded = true
    do {
      try hardware.releaseAll()
      marker.remove()
    } catch {
      succeeded = false
      // Keep the marker: the next helper launch will retry.
      detail = [detail, "release error: \(error.localizedDescription)"].compactMap { $0 }.joined(separator: "; ")
    }
    lease = nil
    hotTicks = 0
    rewriteTicks = 0
    lastWrite = [:]
    if !succeeded { scheduleCleanup() }
    lastRelease = ReleaseEvent(reason: reason, at: now(), detail: detail)
    log("released fans: \(reason.rawValue)\(detail.map { " (\($0))" } ?? "")")
    return succeeded
  }

  private func response(error: String? = nil) -> HelperResponse {
    let current = now()
    return HelperResponse(
      ok: error == nil,
      error: error,
      lease: lease,
      cooldownUntil: cooldownUntil.flatMap { $0 > current ? $0 : nil },
      lastRelease: lastRelease,
      hotLimit: config.hotLimit,
      version: Self.version
    )
  }
}
