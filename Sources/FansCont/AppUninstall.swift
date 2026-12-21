import FanCore
import Foundation
import ServiceManagement

/// The real work behind each `Uninstall.Step`. Blocking (XPC, SMAppService): run it off the main thread.
/// Leaves config.json, state.json and events.jsonl alone, and the app itself for the user to trash.
enum AppUninstall {
  struct Refused: LocalizedError {
    let errorDescription: String?
  }

  static func perform(_ step: Uninstall.Step) throws {
    let helper = Services.entries[0].service
    let agent = Services.entries[1].service
    switch step {
    case .stopAgent:
      do {
        try Services.unregister(agent)
      } catch {
        // Still running: at least tell it to let go of the fans (this is the one change to config.json).
        var config = AgentConfig.load()
        config.auto = false
        try? config.save()
        throw error
      }
    case .releaseFans:
      // Without an enabled helper there is nothing to release (and asking would only start it).
      guard helper.status == .enabled else { return }
      try releaseAndVerify()
    case .stopHelper:
      guard helper.status == .enabled else { return }
      try check(HelperClient(client: "app").shutdown())
    case .removeHelper:
      try Services.unregister(helper)
    case .removeLoginItem:
      try Services.unregister(Services.loginItem)
    case .removeCommandLine:
      try removeCommandLineLink()
    }
  }

  /// release, check the fans themselves, release again, check again. The helper answers "ok" even when its own
  /// hardware write failed (it keeps a marker file and retries at its next launch), so only the SMC counts.
  /// Anything short of "every fan is in system mode" fails the step, and then the helper must stay registered,
  /// since only it can finish the job.
  private static func releaseAndVerify() throws {
    var problem: Error = Refused(errorDescription: "风扇没有确认交还 macOS")
    for _ in 0..<2 {
      do {
        try check(HelperClient(client: "app").release())
      } catch {
        problem = error
        continue
      }
      if waitUntilConfirmed(timeout: 8) { return }
    }
    // Still not confirmed: say so, naming other fan programs if they are running (their manual mode isn't ours to undo; a known program's leftover component doesn't count).
    var names: [String] = []
    for name in ConflictScanner.scanHolders().map(\.displayName) where !names.contains(name) { names.append(name) }
    if case .heldByOthers(let held) = Uninstall.HandBack.check(modes: try? readModes(), others: names) {
      throw Uninstall.FansHeldByOthers(names: held)
    }
    throw problem
  }

  /// The SMC takes a few seconds to show the new mode.
  private static func waitUntilConfirmed(timeout: TimeInterval) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    repeat {
      if Uninstall.HandBack.check(modes: try? readModes(), others: []) == .confirmed { return true }
      Thread.sleep(forTimeInterval: 0.5)
    } while Date() < deadline
    return false
  }

  private static func readModes() throws -> [FanMode?] {
    try SMCFanHardware(smc: try SMC()).readFans().map(\.mode)
  }

  private static func check(_ response: HelperResponse) throws {
    guard response.ok else { throw Refused(errorDescription: response.error ?? "Helper refused the request.") }
  }

  /// `~/.local/bin/fan` is a symlink made by `build-app.sh --install`. Anything else at that path isn't ours.
  private static func removeCommandLineLink() throws {
    let link = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/fan")
    guard let destination = try? FileManager.default.destinationOfSymbolicLink(atPath: link.path),
      Uninstall.isOurCommandLineLink(destination: destination)
    else { return }
    try FileManager.default.removeItem(at: link)
  }
}
