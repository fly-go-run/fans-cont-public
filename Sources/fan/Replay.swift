import FanCore
import Foundation

/// `fan debug replay`: feed a recorded trace through the real Controller and print every decision change.
/// Each line of the trace is JSON with "t" (seconds) and either "temperature" (°C) or "sensors" ({key: °C}).
enum Replay {
  struct Line: Decodable {
    let t: Double
    let temperature: Double?
    let sensors: [String: Double]?

    var controlTemperature: Double? {
      temperature ?? sensors?.filter { SensorGroup.of(key: $0.key) != nil }.values.max()
    }
  }

  struct Row: Encodable {
    let t: Double
    let raw: Double?
    let smoothed: Double?
    let level: Int?
    let rpm: [Int]?
    let reason: String
  }

  static func run(path: String, bias: Double, rules: [FanRule]? = nil, json: Bool) throws {
    let text = try String(contentsOfFile: path, encoding: .utf8)
    let lines = text.split(separator: "\n").compactMap { try? JSONDecoder().decode(Line.self, from: Data($0.utf8)) }
    guard !lines.isEmpty else { throw CLIError("No readable lines in \(path).") }

    // Use this Mac's fan ranges when available, otherwise the M3 Pro's.
    let fans = (try? SMCFanHardware(smc: SMC()).readFans()) ?? [
      FanState(index: 0, actualRPM: 1350, targetRPM: nil, minRPM: 1350, maxRPM: 5349, mode: .system, modeRaw: 3),
      FanState(index: 1, actualRPM: 1458, targetRPM: nil, minRPM: 1458, maxRPM: 5777, mode: .system, modeRaw: 3),
    ]

    let controller = Controller()
    let start = Date(timeIntervalSince1970: 0)
    var rows: [Row] = []
    var lastLevel: Int?? = .none
    var levelChanges = 0
    var heldSeconds = 0.0
    var previousT: Double?

    for line in lines {
      let out = controller.step(ControlInput(
        time: start.addingTimeInterval(line.t), temperature: line.controlTemperature, fans: fans, bias: bias, rules: rules))
      if let previousT, out.level != nil { heldSeconds += line.t - previousT }
      previousT = line.t

      let changed = lastLevel.map { $0 != out.level } ?? true
      if changed {
        if lastLevel != nil { levelChanges += 1 }
        lastLevel = .some(out.level)
      }
      if changed || json {
        rows.append(Row(
          t: line.t, raw: line.controlTemperature, smoothed: out.temperature, level: out.level,
          rpm: out.targets?.map { Int($0.rpm) }, reason: out.reason))
      }
    }

    if json {
      printJSON(rows)
      return
    }
    for row in rows {
      let rpm = row.rpm.map { $0.map(String.init).joined(separator: "/") } ?? "macOS"
      print(String(format: "%6.0fs  %@  %@", row.t, rpm.padding(toLength: 10, withPad: " ", startingAt: 0), row.reason))
    }
    let total = (lines.last!.t - lines.first!.t)
    let setting = rules.map { "rules \(RuleSet.text($0))" } ?? String(format: "bias %+.2f", bias)
    print(String(format: "\n%d level changes over %.0fs, holding %.0f%% of the time (%@)",
      levelChanges, total, total > 0 ? heldSeconds / total * 100 : 0, setting))
  }
}
