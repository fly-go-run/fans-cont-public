import FanCore
import Foundation
import ServiceManagement
import os

/// The helper and the agent, registered with launchd through SMAppService.
/// SMAppService resolves the launchd plists from Bundle.main, so this only works inside FansCont.app.
enum Services {
  struct Entry {
    let name: String
    let service: SMAppService
  }

  static var entries: [Entry] {
    [
      Entry(name: "Helper (root)", service: .daemon(plistName: Identity.helperPlistName)),
      Entry(name: "Agent (auto control)", service: .agent(plistName: Identity.agentPlistName)),
    ]
  }

  static func describe(_ status: SMAppService.Status) -> String {
    switch status {
    case .notRegistered: return "not registered"
    case .enabled: return "enabled"
    case .requiresApproval: return "waiting for approval in System Settings → General → Login Items & Extensions"
    case .notFound: return "not found (the app bundle is missing its launchd plist)"
    @unknown default: return "unknown (\(status.rawValue))"
    }
  }

  /// Registers whatever isn't enabled yet. Returns the errors, one line each. Waiting for approval is not an error.
  static func registerMissing() -> [String] {
    var errors: [String] = []
    for entry in entries where entry.service.status != .enabled {
      do {
        try entry.service.register()
      } catch where entry.service.status == .requiresApproval {
        // register() reports "Operation not permitted" until the user approves; that's the expected first-run path.
      } catch {
        errors.append("\(entry.name): \(error.localizedDescription)")
      }
    }
    return errors
  }

  /// The menu bar app itself as a login item.
  static var loginItem: SMAppService { .mainApp }

  /// The helper or the agent is switched off or waiting in System Settings.
  static var needsApproval: Bool {
    entries.contains { $0.service.status == .requiresApproval }
  }

  /// Only the copy in /Applications registers itself: SMAppService ties the registration to the bundle's location.
  static var runsFromApplications: Bool {
    Bundle.main.bundlePath.hasPrefix("/Applications/")
  }

  /// Explicit `register` (`fan install`): also make the menu bar app start at login, unless it already does.
  static func registerLoginItem() throws {
    guard runsFromApplications, loginItem.status != .enabled, loginItem.status != .requiresApproval else { return }
    try loginItem.register()
    UserDefaults.standard.set(true, forKey: loginItemKey)
  }

  private static let loginItemKey = "didRegisterLoginItem"

  /// The "登录时打开" switch in Settings. Either way the user has now decided, so launch never turns it on again.
  /// Waiting for approval is not an error: the switch stays on and Settings shows what is left to do.
  static func setLoginItem(_ on: Bool) throws {
    UserDefaults.standard.set(true, forKey: loginItemKey)
    if on {
      do {
        try loginItem.register()
      } catch where loginItem.status == .requiresApproval {
        // Expected until the user allows it in System Settings.
      }
    } else {
      try unregister(loginItem)
    }
  }

  /// Unregisters unless there is nothing registered. For `unregister` and the uninstall.
  static func unregister(_ service: SMAppService) throws {
    switch service.status {
    case .enabled, .requiresApproval: try service.unregister()
    default: break
    }
  }

  /// At launch from /Applications: make sure helper and agent are registered, and (once) that the
  /// menu bar app starts at login. The login item is only requested on the first run, so turning it
  /// off in System Settings later sticks.
  /// Blocking: `StatusSource` runs it on its own queue, so an uninstall can't be overtaken by it.
  static func registerAtLaunch() {
    guard runsFromApplications else { return }
    let logger = Logger(subsystem: Identity.bundleID, category: "app")
    for error in registerMissing() {
      logger.error("register failed: \(error, privacy: .public)")
    }
    if !UserDefaults.standard.bool(forKey: loginItemKey) {
      do {
        try registerLoginItem()
      } catch {
        logger.error("login item: \(error.localizedDescription, privacy: .public)")
      }
      UserDefaults.standard.set(true, forKey: loginItemKey)
    }
  }

  /// "重新启动" in the popup: register whatever is missing and restart the agent in the user's domain
  /// (no privileges needed). The helper starts on demand, so the next request brings it back.
  static func restart() {
    guard runsFromApplications else { return }
    _ = registerMissing()
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
    process.arguments = ["kickstart", "-k", "gui/\(getuid())/\(Identity.agentID)"]
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    try? process.run()
    process.waitUntilExit()
  }
}

/// `FansCont register | unregister | status`: what `fan install` and `fan uninstall` run.
enum CommandLineTool {
  static let usage = "usage: FansCont [register|unregister|status|render <dir>]\n"

  @MainActor static func printStatus() {
    for entry in Services.entries {
      print("\(entry.name): \(Services.describe(entry.service.status))")
    }
    print("Menu bar app (login item): \(Services.describe(Services.loginItem.status))")
  }

  static func fail(_ message: String) {
    FileHandle.standardError.write(Data((message + "\n").utf8))
  }

  @MainActor static func run(_ action: String) -> Int32 {
    var failed = false
    switch action {
    case "register":
      var errors = Services.registerMissing()
      do {
        try Services.registerLoginItem()
      } catch {
        errors.append("Menu bar app (login item): \(error.localizedDescription)")
      }
      for error in errors {
        fail(error)
        failed = true
      }
      printStatus()
      if Services.needsApproval {
        print("Opening System Settings — turn on FansCont under \"Allow in the Background\", then run `fan status`.")
        SMAppService.openSystemSettingsLoginItems()
      }
    case "unregister":
      // Login item first, so the app can't register the helper and agent again at the next login.
      if Services.loginItem.status != .notRegistered {
        do {
          try Services.loginItem.unregister()
        } catch {
          fail("Menu bar app (login item): \(error.localizedDescription)")
          failed = true
        }
      }
      // launchd sends SIGTERM to running instances; both hand the fans back to macOS first.
      for entry in Services.entries.reversed() where entry.service.status != .notRegistered {
        do {
          try entry.service.unregister()
        } catch {
          fail("\(entry.name): \(error.localizedDescription)")
          failed = true
        }
      }
      printStatus()
    case "status":
      printStatus()
    default:
      fail(usage)
      return 2
    }
    return failed ? 1 : 0
  }
}
