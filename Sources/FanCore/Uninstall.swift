import Foundation

/// What "卸载 FansCont…" does, one step at a time. The real work lives in the app (SMAppService, XPC, files);
/// this decides the order and makes sure one failure doesn't stop the rest.
public enum Uninstall {
  public enum Step: CaseIterable, Sendable {
    /// Unregistering the agent makes launchd stop it, and it hands the fans back as it exits.
    case stopAgent
    /// Drops any manual lease too ("全速运行", `fan set`).
    case releaseFans
    /// Asks the helper to exit so launchd doesn't keep an unregistered binary around.
    case stopHelper
    case removeHelper
    case removeLoginItem
    case removeCommandLine

    /// Names for the failure summary.
    public var title: String {
      switch self {
      case .stopAgent: return "停止自动控制"
      case .releaseFans: return "交还风扇"
      case .stopHelper: return "停止后台助手"
      case .removeHelper: return "移除后台助手"
      case .removeLoginItem: return "移除登录项"
      case .removeCommandLine: return "移除 fan 命令"
      }
    }
  }

  public struct Failure: Equatable, Sendable {
    public let step: Step
    public let message: String
  }

  /// Whether the fans are with macOS, judged from what the SMC says about them. Strict: only a clear
  /// "no fan is in manual mode" counts. A failed read, an unknown mode or a fan still in manual mode all mean "not confirmed".
  public enum HandBack: Equatable, Sendable {
    case confirmed
    /// Still manual, and other fan programs are running: they most likely hold the fans.
    case heldByOthers([String])
    case unconfirmed

    /// `modes` is nil when the SMC couldn't be read. `others` are the names of other fan programs that are running.
    public static func check(modes: [FanMode?]?, others: [String]) -> HandBack {
      guard let modes else { return .unconfirmed }
      var stillManual = false
      for mode in modes {
        switch mode {
        case .system?: continue
        case .manual?: stillManual = true
        case .other?, nil: return .unconfirmed
        }
      }
      guard stillManual else { return .confirmed }
      return others.isEmpty ? .unconfirmed : .heldByOthers(others)
    }
  }

  /// Thrown by the "release the fans" step when other fan programs are holding them.
  public struct FansHeldByOthers: LocalizedError, Equatable, Sendable {
    public let names: [String]
    public init(names: [String]) { self.names = names }
    public var errorDescription: String? { "Fans are held by \(names.joined(separator: ", "))." }
  }

  public struct Report: Equatable, Sendable {
    public let failures: [Failure]
    /// The fans may still be held by the helper, so its service was left in place: only a helper that starts
    /// up and finds its marker file can hand them back.
    public let helperKept: Bool
    /// Other fan programs found holding the fans; the user has to quit them first.
    public let blockedBy: [String]

    public init(failures: [Failure], helperKept: Bool, blockedBy: [String] = []) {
      self.failures = failures
      self.helperKept = helperKept
      self.blockedBy = blockedBy
    }

    public var succeeded: Bool { failures.isEmpty }
  }

  /// Runs every step in order; a failing step doesn't stop the others, with one exception: if the fans
  /// couldn't be confirmed back with macOS, the helper is neither stopped nor removed.
  public static func run(_ perform: (Step) throws -> Void) -> Report {
    var failures: [Failure] = []
    var helperKept = false
    var blockedBy: [String] = []
    for step in Step.allCases {
      if helperKept, step == .stopHelper || step == .removeHelper { continue }
      do {
        try perform(step)
      } catch {
        failures.append(Failure(step: step, message: error.localizedDescription))
        if step == .releaseFans {
          helperKept = true
          if let held = error as? FansHeldByOthers { blockedBy = held.names }
        }
      }
    }
    return Report(failures: failures, helperKept: helperKept, blockedBy: blockedBy)
  }

  public static let confirmTitle = "卸载 FansCont？"
  public static let confirmText = "卸载会停止自动控制、移除后台服务，风扇交还 macOS。设置文件会保留。"

  public static func finishedTitle(_ report: Report) -> String {
    report.helperKept ? "卸载未完成" : "已卸载"
  }

  /// Text under the title. Mentions failures only when there were some.
  public static func finishedText(_ report: Report) -> String {
    var text = "把 FansCont 从“应用程序”拖到废纸篓即可。"
    if !report.blockedBy.isEmpty {
      let names = report.blockedBy.joined(separator: "、")
      text = "风扇还在由 \(names) 控制。请先退出 \(names)，再打开 FansCont 重新卸载。已保留后台助手，请先不要删除 App。"
    } else if report.helperKept {
      text = "风扇未能交还 macOS，已保留后台助手；再次打开 FansCont 时它会自动重试。请先不要删除 App。"
    }
    // The fans are already explained above.
    let others = report.failures.filter { $0.step != .releaseFans }
    if !others.isEmpty {
      let names = others.map(\.step.title).joined(separator: "、")
      text += "\n\n以下几项没有完成：\(names)。可以在“系统设置 → 通用 → 登录项与扩展”里手动关闭。"
    }
    return text
  }

  /// `~/.local/bin/fan` (made by `build-app.sh --install`) is ours to remove only when it points into a FansCont app.
  public static func isOurCommandLineLink(destination: String) -> Bool {
    destination.hasSuffix("/FansCont.app/Contents/MacOS/fan")
  }
}
