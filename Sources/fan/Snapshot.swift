import FanCore
import Foundation

/// Plain-text rendering of a `Snapshot` for the terminal. The data lives in FanCore.
extension Snapshot {
  var text: String {
    var lines: [String] = []
    let owner: String
    switch control.owner {
    case "fanscont": owner = "FansCont"
    case "other": owner = "another program"
    default: owner = "macOS"
    }
    lines.append(row("Control", [owner, control.detail].compactMap { $0 }.joined(separator: " · ")))
    lines.append(row("Auto", autoLine))
    if let rules = agent.rules, agent.mode == .rules {
      lines.append(row("Rules", rules.map { "≥\($0.above)°C \($0.percent)%" }.joined(separator: " · ")))
    }

    var temps: [String] = []
    if let cpu { temps.append("CPU \(cpu.celsiusText) (\(cpu.key))") }
    if let gpu { temps.append("GPU \(gpu.celsiusText)") }
    lines.append(row("Temps", temps.isEmpty ? "unreadable" : temps.joined(separator: "   ")))

    for fan in fans {
      var parts = ["\(fan.actualRPM) rpm"]
      if let target = fan.targetRPM { parts.append("→ \(target)") }
      parts.append("[\(fan.minRPM)–\(fan.maxRPM)]")
      parts.append(fan.mode)
      lines.append(row("Fan \(fan.index)", parts.joined(separator: "  ")))
    }

    if helper.available {
      var parts = ["v\(helper.version ?? "?")"]
      if let cooldown = helper.cooldownUntil { parts.append("protection cooldown \(formatRemaining(cooldown))") }
      if let last = helper.lastRelease {
        parts.append("last release: \(last.reason.rawValue) \(formatAgo(last.at))\(last.detail.map { " (\($0))" } ?? "")")
      }
      lines.append(row("Helper", parts.joined(separator: " · ")))
    } else {
      lines.append(row("Helper", "not reachable — \(helper.error ?? "unknown error")"))
    }

    if !conflicts.isEmpty {
      lines.append(row("Conflicts", conflicts.map { "\($0.name) (pid \($0.pid))" }.joined(separator: ", ")))
    }
    if !helpers.isEmpty {
      lines.append(row("Helpers", helpers.map { "\($0.name) (pid \($0.pid))" }.joined(separator: ", ") + " (not blocking)"))
    }
    return lines.joined(separator: "\n")
  }

  var autoLine: String {
    guard agent.auto else { return "off — run `fan auto` to turn on" }
    let balance = agent.mode == .rules ? "custom rules" : "\(agent.balance) (bias \(String(format: "%+.2f", agent.bias)))"
    guard agent.running, let state = agent.state else { return "on · \(balance) · agent not running" }
    return "\(balance) · \(state.reason)"
  }

  /// Plain-language answer to "why are the fans like this?"
  var whyText: String {
    var lines: [String] = []
    let fanText = fans.map { "\($0.actualRPM)" }.joined(separator: " / ") + " rpm"
    switch control.owner {
    case "fanscont" where helper.lease?.client == Identity.agentClient:
      lines.append("FansCont is driving the fans (\(fanText)): \(agent.state?.reason ?? "automatic control").")
    case "fanscont":
      lines.append("A manual setting holds the fans at \(fanText) (\(control.detail ?? "")). Automatic control resumes when it ends; `fan auto` doesn't cut it short, `fan system` does.")
    case "other":
      lines.append("Another program holds the fans (\(control.detail ?? "unknown")). Quit it to let FansCont or macOS take over.")
    default:
      if !agent.auto {
        lines.append("macOS is driving the fans (\(fanText)) because automatic control is off. `fan auto` turns it on.")
      } else if !agent.running {
        lines.append("macOS is driving the fans (\(fanText)). The FansCont agent isn't running — try `fan install`.")
      } else {
        lines.append("macOS is driving the fans (\(fanText)): \(agent.state?.reason ?? "nothing needs help").")
      }
    }
    if let last = helper.lastRelease, Date().timeIntervalSince(last.at) < 600, last.reason == .protection || last.reason == .reclaimed {
      lines.append("Note: \(formatAgo(last.at)) the helper gave the fans back to macOS (\(last.reason.rawValue): \(last.detail ?? "")).")
    }
    if agent.mode == .rules {
      lines.append("Mode: custom rules (`fan rules` shows them, `fan mode smart` goes back to the balance).")
    } else {
      lines.append("Balance: \(agent.balance) (bias \(String(format: "%+.2f", agent.bias))). `fan quieter` / `fan cooler` to shift it.")
    }
    return lines.joined(separator: "\n")
  }

  private func row(_ label: String, _ value: String) -> String {
    label.padding(toLength: 10, withPad: " ", startingAt: 0) + value
  }
}

extension SensorJSON {
  fileprivate var celsiusText: String { String(format: "%.1f°C", celsius) }
}
