import Darwin
import Foundation

public struct ConflictingProcess: Codable, Equatable, Sendable {
  public let pid: Int32
  public let path: String
  public let kind: Kind
  /// A program we know by name. An unknown component (some other fan/SMC helper) can't be told apart from
  /// something that is steering the fans right now.
  public let isKnown: Bool
  /// What a person would call the program, for the few we know by name.
  public let displayName: String

  /// A fan program's main app, or the root component it leaves behind.
  public enum Kind: String, Sendable {
    /// The program the user runs (`/Applications/TG Pro.app/Contents/MacOS/TG Pro`). While it is running it may
    /// write the fans at any moment, so FansCont stays out of the way.
    case app
    /// A privileged background component (`/Library/PrivilegedHelperTools/...`). Many of them start at boot and
    /// stay resident without anyone using the app; they only write the fans when their app asks.
    case helper
  }

  /// Classifies the process by its path (and, for an app, its bundle identifier).
  public init(pid: Int32, path: String) {
    self.init(pid: pid, path: path, bundleID: { AppBundleIDs.lookup(appPath: $0) })
  }

  init(pid: Int32, path: String, bundleID: (String) -> String?) {
    let program = ConflictScanner.knownProgram(path: path, bundleID: bundleID)
    self.pid = pid
    self.path = path
    kind = ConflictScanner.classify(path: path, bundleID: bundleID) ?? .helper
    isKnown = program != nil
    displayName = program?.name ?? URL(fileURLWithPath: path).lastPathComponent
  }

  /// The JSON stays `{pid, path}`; the rest is worked out again from the path.
  private enum CodingKeys: String, CodingKey {
    case pid, path
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    self.init(pid: try container.decode(Int32.self, forKey: .pid), path: try container.decode(String.self, forKey: .path))
  }

  public var name: String {
    URL(fileURLWithPath: path).lastPathComponent
  }
}

/// Finds other fan-control programs that would fight us over the same SMC keys.
///
/// Only a running main app blocks FansCont. A background component on its own doesn't: Macs Fan Control's
/// root helper, for one, starts at boot and stays even when nobody has opened the app for months.
/// A fan switched to manual mode by someone else is a separate signal (see `HelperCore`).
public enum ConflictScanner {
  /// A fan program we know by name.
  struct KnownProgram {
    let name: String
    /// CFBundleIdentifier of its main app. Looked up in the app's Info.plist, so a renamed or relocated copy
    /// is still recognised.
    let bundleIDs: [String]
    /// Part of the helper's launchd label, which is also its file name under PrivilegedHelperTools.
    let helperMarker: String
  }

  /// Stats is left out on purpose: most people use it to read temperatures, so its app being open says nothing
  /// about the fans. If it does write them, the manual-mode check catches that.
  static let knownPrograms = [
    // Bundle IDs read from the installed apps' Info.plist.
    KnownProgram(name: "TG Pro", bundleIDs: ["com.tunabellysoftware.tgpro"], helperMarker: "com.tunabellysoftware.TGFanHelper"),
    KnownProgram(name: "Macs Fan Control", bundleIDs: ["com.crystalidea.macsfancontrol"], helperMarker: "com.crystalidea.macsfancontrol"),
    // Not verified on a real install (not available here); from the project's public sources.
    KnownProgram(name: "smcFanControl", bundleIDs: ["com.eidac.smcFanControl2", "com.eidac.smcFanControl"], helperMarker: "smcFanControl"),
  ]

  /// The programs whose main app is running: the ones that stop FansCont from taking the fans.
  public static func scan(excludingPrefix ownPrefix: String = Identity.bundleID) -> [ConflictingProcess] {
    scanAll(excludingPrefix: ownPrefix).filter { $0.kind == .app }
  }

  /// Every fan program process, apps and helpers.
  public static func scanAll(excludingPrefix ownPrefix: String = Identity.bundleID) -> [ConflictingProcess] {
    allProcesses().filter { classify(path: $0.path, ownPrefix: ownPrefix) != nil }
  }

  /// Everything that may be steering the fans right now: running apps, and background components we can't
  /// vouch for. (A known program's component without its app is only a leftover.)
  public static func scanHolders(excludingPrefix ownPrefix: String = Identity.bundleID) -> [ConflictingProcess] {
    scanAll(excludingPrefix: ownPrefix).filter { $0.kind == .app || !$0.isKnown }
  }

  /// nil: not a fan program (or ours). `bundleID` finds an app's identifier from the path of its bundle folder.
  static func classify(
    path: String, ownPrefix: String = Identity.bundleID, bundleID: (String) -> String? = { AppBundleIDs.lookup(appPath: $0) }
  ) -> ConflictingProcess.Kind? {
    let name = URL(fileURLWithPath: path).lastPathComponent
    if name.hasPrefix(ownPrefix) || path.contains("/FansCont.app/") {
      return nil
    }
    if let id = mainAppBundleID(path: path, bundleID: bundleID), knownPrograms.contains(where: { $0.bundleIDs.contains(id) }) {
      return .app
    }
    if knownPrograms.contains(where: { path.contains($0.helperMarker) }) {
      return .helper
    }
    // Any other root component whose name mentions fans or the SMC.
    guard path.hasPrefix("/Library/PrivilegedHelperTools/") else {
      return nil
    }
    let lowered = name.lowercased()
    return lowered.contains("fan") || lowered.contains("smc") ? .helper : nil
  }

  static func knownProgram(path: String, bundleID: (String) -> String? = { AppBundleIDs.lookup(appPath: $0) }) -> KnownProgram? {
    if let id = mainAppBundleID(path: path, bundleID: bundleID), let match = knownPrograms.first(where: { $0.bundleIDs.contains(id) }) {
      return match
    }
    return knownPrograms.first { path.contains($0.helperMarker) }
  }

  /// For `/X/Foo.app/Contents/MacOS/foo`: the bundle identifier of `/X/Foo.app`. The innermost app counts, so a
  /// login-item helper nested inside a fan program's bundle is judged by its own identifier.
  static func mainAppBundleID(path: String, bundleID: (String) -> String?) -> String? {
    guard let range = path.range(of: ".app/Contents/MacOS/", options: .backwards) else { return nil }
    return bundleID(String(path[..<range.lowerBound]) + ".app")
  }

  static func allProcesses() -> [ConflictingProcess] {
    let capacity = proc_listallpids(nil, 0)
    guard capacity > 0 else { return [] }

    var pids = [pid_t](repeating: 0, count: Int(capacity) + 64)
    let count = pids.withUnsafeMutableBufferPointer { buffer in
      proc_listallpids(buffer.baseAddress, Int32(buffer.count * MemoryLayout<pid_t>.size))
    }
    guard count > 0 else { return [] }

    var pathBuffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
    return pids.prefix(Int(count)).compactMap { pid in
      guard pid > 0 else { return nil }
      let length = proc_pidpath(pid, &pathBuffer, UInt32(pathBuffer.count))
      guard length > 0 else { return nil }
      let bytes = pathBuffer.prefix(Int(length)).map { UInt8(bitPattern: $0) }
      return ConflictingProcess(pid: pid, path: String(decoding: bytes, as: UTF8.self))
    }
  }
}

/// Bundle identifiers by app folder, read once per app: only processes inside an `.app/Contents/MacOS/` get here,
/// so a scan every couple of seconds costs a dictionary lookup per app after the first.
enum AppBundleIDs {
  private static let lock = NSLock()
  nonisolated(unsafe) private static var cache: [String: String?] = [:]

  static func lookup(appPath: String) -> String? {
    lock.lock()
    defer { lock.unlock() }
    if let cached = cache[appPath] { return cached }
    let plist = URL(fileURLWithPath: appPath).appendingPathComponent("Contents/Info.plist")
    var id: String?
    if let data = try? Data(contentsOf: plist),
      let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
    {
      id = info["CFBundleIdentifier"] as? String
    }
    cache[appPath] = .some(id)
    return id
  }
}
