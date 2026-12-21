import FanCore
import Foundation

let usage = """
  fan — quiet fan control for Apple Silicon Macs

  Usage:
    fan status [--json]                     Temperatures, fan speeds and who controls them
    fan why [--json]                        Why the fans are doing what they're doing
    fan auto                                Automatic control on (the default)
    fan system                              Automatic control off; fans go back to macOS now
    fan quieter | cooler                    Shift the automatic balance one step (smart mode)
    fan mode [smart|rules]                  Show or switch how the speed is decided
    fan rules                               Show the custom rules ("from X°C, fans at Y%")
    fan rules set 80:30,90:60,98:100        Set the rules (1–5 steps, 40–105°C, ≥3°C apart) and use them
    fan rules preset <name>                 quiet | balanced | cool | steady (安静 | 均衡 | 凉快 | 持续低速)
    fan set <all|N> <value> [--for 10m]     Manual override until the lease expires, then back to auto
                                            value: 40% | 3000 | 3000rpm  (0% = hardware minimum)
    fan log [--since 1h] [--json]           Recent automatic-control decisions
    fan install | uninstall                 Register / remove the background helper and agent

  Debug:
    fan debug sensors [--json]              Every temperature sensor
    fan debug keys [prefix]                 List SMC keys
    fan debug read <KEY>                    Read one SMC key
    fan debug restart-helper                Release fans and restart the helper
    fan debug replay <trace.jsonl> [--bias B] [--rules 80:30,90:60|config]
                                            Run a recorded temperature trace through the controller

  Every command accepts --json. Leases default to 10m, max 4h; when one expires the fans go back to macOS.
  """

struct Invocation {
  var positional: [String] = []
  var json = false
  var duration: String?
  var bias: Double?
  var since: String?
  var rules: String?

  init(_ args: [String]) throws {
    var iterator = args.makeIterator()
    while let arg = iterator.next() {
      switch arg {
      case "--json":
        json = true
      case "--bias":
        guard let value = iterator.next().flatMap(Double.init), (-1...1).contains(value) else {
          throw CLIError("--bias needs a number from -1 (quiet) to 1 (cool)")
        }
        bias = value
      case "--rules":
        guard let value = iterator.next() else { throw CLIError("--rules needs steps like 80:30,90:60,98:100, or 'config'") }
        rules = value
      case "--since":
        guard let value = iterator.next() else { throw CLIError("--since needs a duration, e.g. 1h") }
        since = value
      case "--for":
        guard let value = iterator.next() else { throw CLIError("--for needs a duration, e.g. 10m") }
        duration = value
      case "-h", "--help":
        positional = ["help"]
        return
      default:
        positional.append(arg)
      }
    }
  }

  var command: String { positional.first ?? "status" }
  var args: [String] { Array(positional.dropFirst()) }
}

struct CLIError: LocalizedError {
  let errorDescription: String?
  init(_ message: String) { errorDescription = message }
}

@main
enum Fan {
  static func main() {
    let invocation: Invocation
    do {
      invocation = try Invocation(Array(CommandLine.arguments.dropFirst()))
      try run(invocation)
    } catch {
      if CommandLine.arguments.contains("--json") {
        printJSON(ErrorJSON(ok: false, error: error.localizedDescription))
      } else {
        FileHandle.standardError.write(Data("error: \(error.localizedDescription)\n".utf8))
      }
      exit(1)
    }
  }

  static func run(_ inv: Invocation) throws {
    switch inv.command {
    case "help":
      print(usage)
    case "status":
      try status(json: inv.json)
    case "set":
      try set(inv)
    case "system":
      try system(json: inv.json)
    case "auto":
      try updateConfig(json: inv.json) { $0.auto = true }
    case "quieter":
      try updateConfig(json: inv.json) { $0.bias = max(-1, $0.bias - biasStep) }
    case "cooler":
      try updateConfig(json: inv.json) { $0.bias = min(1, $0.bias + biasStep) }
    case "mode":
      try mode(inv)
    case "rules":
      try rules(inv)
    case "why":
      try why(json: inv.json)
    case "log":
      try log(since: inv.duration ?? inv.since ?? "1h", json: inv.json)
    case "install":
      try runApp("register")
    case "uninstall":
      try runApp("unregister")
    case "debug":
      try debug(inv)
    default:
      throw CLIError("Unknown command '\(inv.command)'. Run `fan help`.")
    }
  }

  // MARK: status

  static func status(json: Bool) throws {
    let snapshot = try Snapshot.capture()
    if json {
      printJSON(snapshot)
    } else {
      print(snapshot.text)
    }
  }

  // MARK: set / system

  static func set(_ inv: Invocation) throws {
    guard inv.args.count == 2 else {
      throw CLIError("Usage: fan set <all|N> <40%|3000rpm> [--for 10m]")
    }
    let ttl = try parseDuration(inv.duration ?? "10m")
    let smc = try SMC()
    let hardware = SMCFanHardware(smc: smc)
    let fans = try hardware.readFans()
    let selected = try select(inv.args[0], from: fans)
    let speed = try Speed(parsing: inv.args[1])
    let targets = selected.map { FanTarget(fan: $0.index, rpm: speed.rpm(for: $0)) }

    let response = try HelperClient(client: "cli").apply(targets, ttl: ttl)
    guard response.ok else {
      throw CLIError(response.error ?? "Helper refused the request.")
    }

    // The SMC takes a few seconds to report new values; wait so the output shows the real state.
    let applied = response.lease?.targets ?? targets
    waitUntil(timeout: 8) {
      guard let now = try? hardware.readFans() else { return false }
      return applied.allSatisfy { target in
        guard let fan = now.first(where: { $0.index == target.fan }) else { return true }
        return fan.mode == .manual && abs((fan.targetRPM ?? 0) - target.rpm) < 2
      }
    }
    try status(json: inv.json)
  }

  static func system(json: Bool) throws {
    var config = AgentConfig.load()
    config.auto = false
    try config.save()
    let response = try HelperClient(client: "cli").release()
    guard response.ok else {
      throw CLIError(response.error ?? "Helper refused the request.")
    }
    let hardware = SMCFanHardware(smc: try SMC())
    waitUntil(timeout: 8) {
      (try? hardware.readFans())?.allSatisfy { $0.mode != .manual } ?? false
    }
    try status(json: json)
  }

  // MARK: auto / balance / why / log

  static let biasStep = 0.25

  static func updateConfig(json: Bool, _ change: (inout AgentConfig) -> Void) throws {
    var config = AgentConfig.load()
    change(&config)
    try config.save()
    if json {
      printJSON(config)
      return
    }
    if config.auto {
      print("Automatic control on · \(balanceLabel(config.bias)) (bias \(String(format: "%+.2f", config.bias)))")
      if config.activeRules != nil {
        print("Custom rules are in use, so this has no effect until `fan mode smart`.")
      }
    } else {
      print("Automatic control is off; balance set to \(balanceLabel(config.bias)). Run `fan auto` to turn it on.")
    }
  }

  // MARK: mode / rules

  struct RulesJSON: Encodable {
    let mode: AdjustMode
    /// The saved steps, also while the mode is smart.
    let rules: [FanRule]?
  }

  static func ruleLines(_ rules: [FanRule]) -> [String] {
    rules.map { "  from \(String(format: "%3d", $0.above))°C  →  \($0.percent)%" }
  }

  static func showRules(_ config: AgentConfig, json: Bool) {
    if json {
      printJSON(RulesJSON(mode: config.mode, rules: config.rules))
      return
    }
    guard let rules = config.rules else {
      print("Mode: smart. No custom rules saved. `fan rules preset balanced` or `fan rules set 80:30,90:60,98:100` creates some.")
      return
    }
    if let preset = RulePresets.matching(rules) {
      print("Mode: \(config.mode.rawValue)  ·  rules: \(preset.key) (\(preset.name))")
    } else {
      print("Mode: \(config.mode.rawValue)  ·  rules:")
    }
    for line in ruleLines(rules) { print(line) }
    print("  below \(rules[0].above)°C the fans are left to macOS. 0% is the fan's minimum speed, not a stop.")
    if config.mode == .smart { print("Smart mode is active, so these are not in use. `fan mode rules` switches.") }
  }

  static func mode(_ inv: Invocation) throws {
    guard let wanted = inv.args.first else {
      let config = AgentConfig.load()
      if inv.json { printJSON(RulesJSON(mode: config.mode, rules: config.rules)) } else { print(config.mode.rawValue) }
      return
    }
    guard let mode = AdjustMode(rawValue: wanted.lowercased()) else {
      throw CLIError("Usage: fan mode smart|rules")
    }
    let config = AgentConfig.load().switching(to: mode)
    try config.save()
    showRules(config, json: inv.json)
    if !inv.json, mode == .smart { print("Smart mode: `fan quieter | cooler` sets the balance.") }
  }

  static func rules(_ inv: Invocation) throws {
    let config = AgentConfig.load()
    switch inv.args.first {
    case nil:
      showRules(config, json: inv.json)
    case "set":
      let spec = inv.args.dropFirst().joined(separator: ",")
      guard !spec.isEmpty else { throw CLIError("Usage: fan rules set 80:30,90:60,98:100") }
      let rules = try RuleSet.parse(spec)
      guard let next = config.settingRules(rules) else { throw CLIError("No usable rules in '\(spec)'.") }
      try next.save()
      showRules(next, json: inv.json)
    case "preset":
      guard let name = inv.args.dropFirst().first else {
        throw CLIError("Usage: fan rules preset quiet|balanced|cool|steady")
      }
      guard let preset = RulePresets.named(name), let next = config.settingRules(preset.rules) else {
        throw CLIError("Unknown preset '\(name)'. Use quiet, balanced, cool or steady (安静, 均衡, 凉快, 持续低速).")
      }
      try next.save()
      showRules(next, json: inv.json)
    default:
      throw CLIError("Usage: fan rules [set 80:30,90:60,98:100 | preset <name>]")
    }
  }

  static func why(json: Bool) throws {
    let snapshot = try Snapshot.capture()
    if json {
      printJSON(WhyJSON(control: snapshot.control, agent: snapshot.agent, config: AgentConfig.load()))
      return
    }
    print(snapshot.whyText)
  }

  static func log(since raw: String, json: Bool) throws {
    let since = Date().addingTimeInterval(-(try parseDuration(raw)))
    let events = AgentFiles.readEvents(since: since)
    if json {
      printJSON(events)
      return
    }
    if events.isEmpty {
      print("No decisions in the last \(raw).")
      return
    }
    let formatter = DateFormatter()
    formatter.dateFormat = "MM-dd HH:mm:ss"
    for event in events {
      let temp = event.detail.contains("°C") ? "" : event.temperature.map { String(format: " · %.0f°C", $0) } ?? ""
      print("\(formatter.string(from: event.at))  \(event.kind.rawValue.padding(toLength: 9, withPad: " ", startingAt: 0))\(event.detail)\(temp)")
    }
  }

  static func select(_ raw: String, from fans: [FanState]) throws -> [FanState] {
    guard !fans.isEmpty else { throw FanControlError.noFans }
    if raw == "all" { return fans }
    guard let index = Int(raw), let fan = fans.first(where: { $0.index == index }) else {
      throw CLIError("Fan '\(raw)' not found. This Mac has fans 0...\(fans.count - 1), or use 'all'.")
    }
    return [fan]
  }

  static func waitUntil(timeout: TimeInterval, _ done: () -> Bool) {
    let deadline = Date().addingTimeInterval(timeout)
    while !done(), Date() < deadline {
      Thread.sleep(forTimeInterval: 0.5)
    }
  }

  // MARK: install

  /// SMAppService only works from the app bundle's main executable, so delegate to it.
  static func runApp(_ action: String) throws {
    let me = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
    let resolved = Bundle.main.executableURL?.resolvingSymlinksInPath() ?? me
    let app = resolved.deletingLastPathComponent().appendingPathComponent("FansCont")
    guard resolved.path.contains(".app/Contents/MacOS/"), FileManager.default.isExecutableFile(atPath: app.path) else {
      throw CLIError("`fan \(action == "register" ? "install" : "uninstall")` must run from the installed app (FansCont.app/Contents/MacOS/fan). Build it with scripts/build-app.sh --install.")
    }
    let process = Process()
    process.executableURL = app
    process.arguments = [action]
    try process.run()
    process.waitUntilExit()
    if process.terminationStatus != 0 {
      exit(process.terminationStatus)
    }
  }

  // MARK: debug

  static func debug(_ inv: Invocation) throws {
    guard let sub = inv.args.first else {
      throw CLIError("Usage: fan debug sensors|keys|read|restart-helper")
    }
    switch sub {
    case "sensors":
      let readings = try SensorScanner.temperatureReadings(smc: SMC())
      if inv.json {
        printJSON(readings.map { SensorJSON($0) })
      } else {
        for reading in readings {
          print("\(reading.key)  \(String(format: "%6.2f", reading.value))°C  \(reading.type)")
        }
      }
    case "keys":
      for key in try SMC().enumerateKeys(prefix: inv.args.dropFirst().first) {
        print(key)
      }
    case "read":
      guard let key = inv.args.dropFirst().first else { throw CLIError("Usage: fan debug read <KEY>") }
      let value = try SMC().read(key)
      print("\(value.key) type=\(value.trimmedType) size=\(value.size) raw=0x\(value.hex) value=\(value.decodedDescription)")
    case "replay":
      guard let path = inv.args.dropFirst().first else {
        throw CLIError("Usage: fan debug replay <trace.jsonl> [--bias B] [--rules 80:30,90:60|config]")
      }
      var rules: [FanRule]?
      if let spec = inv.rules {
        if spec == "config" {
          let config = AgentConfig.load()
          guard let saved = config.rules else { throw CLIError("config.json has no rules. Use --rules 80:30,90:60,98:100.") }
          rules = saved
        } else {
          rules = try RuleSet.parse(spec)
        }
      }
      try Replay.run(path: path, bias: inv.bias ?? 0, rules: rules, json: inv.json)
    case "restart-helper":
      let response = try HelperClient(client: "cli").shutdown()
      print(response.ok ? "Helper released the fans and exited; launchd starts it again on demand." : (response.error ?? "failed"))
    default:
      throw CLIError("Unknown debug command '\(sub)'.")
    }
  }
}

// MARK: - Parsing

enum Speed {
  case percent(Double)
  case rpm(Double)

  init(parsing raw: String) throws {
    let lowered = raw.lowercased()
    if lowered.hasSuffix("%"), let value = Double(lowered.dropLast()) {
      guard (0...100).contains(value) else { throw CLIError("Percent must be 0–100.") }
      self = .percent(value)
    } else if lowered.hasSuffix("rpm"), let value = Double(lowered.dropLast(3)) {
      self = .rpm(value)
    } else if let value = Double(lowered) {
      // A bare number up to 100 is a percent; anything bigger is RPM.
      self = value <= 100 ? .percent(value) : .rpm(value)
    } else {
      throw CLIError("Can't read speed '\(raw)'. Use 40% or 3000rpm.")
    }
  }

  func rpm(for fan: FanState) -> Double {
    switch self {
    case .percent(let percent):
      return fan.minRPM + (fan.maxRPM - fan.minRPM) * percent / 100
    case .rpm(let rpm):
      return fan.clamp(rpm)
    }
  }
}

func parseDuration(_ raw: String) throws -> TimeInterval {
  let units: [(String, Double)] = [("h", 3600), ("m", 60), ("s", 1)]
  for (suffix, scale) in units where raw.hasSuffix(suffix) {
    if let value = Double(raw.dropLast(suffix.count)), value > 0 {
      return value * scale
    }
  }
  if let seconds = Double(raw), seconds > 0 {
    return seconds
  }
  throw CLIError("Can't read duration '\(raw)'. Use 90s, 10m or 1h.")
}

// MARK: - Output

func printJSON<T: Encodable>(_ value: T) {
  let encoder = IPCCoding.encoder()
  encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
  if let data = try? encoder.encode(value) {
    print(String(decoding: data, as: UTF8.self))
  }
}

struct WhyJSON: Encodable {
  let control: Snapshot.Control
  let agent: Snapshot.Agent
  let config: AgentConfig
}

struct ErrorJSON: Encodable {
  let ok: Bool
  let error: String
}
