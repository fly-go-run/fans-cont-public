import FanCore
import Foundation

/// All the blocking work behind the popup: SMC reads, the helper's XPC, SMAppService, file I/O.
/// Everything runs on one background queue, so the main thread never waits on any of it.
final class StatusSource: @unchecked Sendable {
  private let queue = DispatchQueue(label: "\(Identity.bundleID).status", qos: .utility)
  // Touched only on `queue`.
  private let reader = SnapshotReader(client: "app")
  private var approval = false
  private var approvalChecked = Date.distantPast
  /// Smooths our own die readings like the agent smooths its own, for when the agent has no temperature to show
  /// (automatic control off). Not fed while the agent's number is in use, so it starts over once we need it again.
  private var smoother = TemperatureSmoother()
  /// The app's own die sensor reader, only for the menu bar number while the popup is closed and the agent has none.
  private var dieReader: (smc: SMC, keys: [String])?

  /// How long after launch a missing agent is not yet a problem (it may still be starting at login).
  private static let agentGrace: TimeInterval = 20
  private var graceUntil = Date().addingTimeInterval(StatusSource.agentGrace)
  /// Set when the uninstall starts running on `queue`. Everything queued earlier has finished by then, and
  /// anything queued later does nothing, so nothing can register or take hold of anything again.
  private var closed = false

  /// `full` reads the SMC, the helper and the conflict scan too (popup open).
  /// Otherwise it only reads config.json and state.json, which is all the icon needs. `wantsTemperature` is the
  /// "在菜单栏显示温度" setting: then a closed read also takes a die reading when the agent publishes none.
  func read(full: Bool, wantsTemperature: Bool = false) async -> StatusInput {
    await withCheckedContinuation { continuation in
      queue.async {
        continuation.resume(returning: self.readNow(full: full, wantsTemperature: wantsTemperature))
      }
    }
  }

  /// "全速运行 30 分钟": every fan at its maximum under its own client name. False if the helper said no or
  /// couldn't be reached; the popup then shows the reason (cooldown, other program, services) on its next read.
  func startFullSpeed() async -> Bool {
    await withCheckedContinuation { continuation in
      queue.async {
        if self.closed {
          continuation.resume(returning: false)
          return
        }
        do {
          let fans = try SMCFanHardware(smc: try SMC()).readFans()
          let response = try HelperClient(client: FullSpeed.client).apply(
            FullSpeed.targets(for: fans), ttl: FullSpeed.duration)
          continuation.resume(returning: response.ok)
        } catch {
          continuation.resume(returning: false)
        }
      }
    }
  }

  /// The settings window's "试听 5 秒": every fan at the selected step's speed for five seconds. The helper decides
  /// whether it may (not over a manual or full-speed lease) and never lets it go below the agent's speeds. Returns when
  /// the lease ends (the helper starts counting once the fans are really taken, which can take seconds), or nil if
  /// the helper said no or couldn't be reached.
  func startPreview(percent: Int) async -> Date? {
    await withCheckedContinuation { continuation in
      queue.async {
        if self.closed {
          continuation.resume(returning: nil)
          return
        }
        do {
          let fans = try SMCFanHardware(smc: try SMC()).readFans()
          let response = try HelperClient(client: RulePreview.client).apply(
            RulePreview.targets(for: fans, percent: percent), ttl: RulePreview.duration)
          continuation.resume(returning: response.ok ? response.lease?.expiresAt : nil)
        } catch {
          continuation.resume(returning: nil)
        }
      }
    }
  }

  /// Ends a preview early. The helper only lets go of a lease that is the preview's own, so a manual setting that
  /// took over in the meantime is left alone.
  func stopPreview() async {
    await withCheckedContinuation { continuation in
      queue.async {
        if !self.closed {
          _ = try? HelperClient(client: RulePreview.client).release(onlyIfOwner: true)
        }
        continuation.resume()
      }
    }
  }

  /// Hand the fans back to macOS now, like `fan system`. Errors are ignored: the agent releases on its
  /// own as soon as it sees `auto` turned off, so this only matters for a manual lease it doesn't hold.
  func releaseFans() async {
    await withCheckedContinuation { continuation in
      queue.async {
        if !self.closed { _ = try? HelperClient(client: "app").release() }
        continuation.resume()
      }
    }
  }

  /// "重新启动": re-register what is missing and restart the agent.
  func restartServices() async {
    await withCheckedContinuation { continuation in
      queue.async {
        if !self.closed {
          // The agent needs a moment to come back and write state.json.
          self.graceUntil = Date().addingTimeInterval(10)
          Services.restart()
        }
        continuation.resume()
      }
    }
  }

  /// At launch from /Applications: register what is missing. On the same queue as the uninstall, and does nothing
  /// once that has started.
  func registerAtLaunch() {
    queue.async {
      if !self.closed { Services.registerAtLaunch() }
    }
  }

  /// "卸载 FansCont…": runs the steps on the same queue as everything else, behind whatever is already queued.
  func uninstall() async -> Uninstall.Report {
    await withCheckedContinuation { continuation in
      queue.async {
        self.closed = true
        continuation.resume(returning: Uninstall.run { try AppUninstall.perform($0) })
      }
    }
  }

  /// One smoothed die reading, sharing the smoother with the popup-open path.
  private func ownTemperature(now: Date) -> Double? {
    if dieReader == nil, let smc = try? SMC() {
      let keys = SensorScanner.hotspotKeys(smc: smc)
      if !keys.isEmpty { dieReader = (smc, keys) }
    }
    guard let reader = dieReader, let raw = SensorScanner.hottest(smc: reader.smc, keys: reader.keys)?.value else {
      return nil
    }
    return smoother.add(raw, at: now)
  }

  private func readNow(full: Bool, wantsTemperature: Bool) -> StatusInput {
    let now = Date()
    let grace = now < graceUntil
    // Approval rarely changes: look at it whenever the popup is open, while it is pending, and once a minute.
    if full || approval || now.timeIntervalSince(approvalChecked) > 60 {
      approval = Services.needsApproval
      approvalChecked = now
    }
    if full, let snapshot = try? reader.capture(skipDieSensorsIfAgentReports: true) {
      var input = snapshot.statusInput(
        now: now, needsApproval: approval, suppressAgentNotice: grace, canRestartServices: Services.runsFromApplications)
      if let raw = input.live?.temperature {
        input.live?.temperature = smoother.add(raw, at: now)
      }
      return input
    }
    var input = StatusInput.fromFiles(
      now: now, needsApproval: approval, suppressAgentNotice: grace, canRestartServices: Services.runsFromApplications)
    if !wantsTemperature {
      dieReader = nil
    } else if !(input.agentRunning && input.state?.temperature != nil) {
      input.ownTemperature = ownTemperature(now: now)
    }
    return input
  }
}
