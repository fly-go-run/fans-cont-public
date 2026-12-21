import Foundation

/// How the agent decides the fan speed.
public enum AdjustMode: String, Codable, Sendable {
  /// The "quiet ↔ cool" preference (bias) drives six automatic levels.
  case smart
  /// The user's own steps: "from X °C, run the fans at Y %".
  case rules
}

/// One step of the custom rules: from `above` °C on, run the fans at `percent` of their range.
public struct FanRule: Codable, Equatable, Hashable, Sendable {
  public var above: Int
  public var percent: Int

  public init(above: Int, percent: Int) {
    self.above = above
    self.percent = percent
  }

  private enum CodingKeys: String, CodingKey { case above, percent }

  /// Whole numbers; a hand-edited 80.0 or 80.4 is accepted and rounded.
  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    func number(_ key: CodingKeys) throws -> Int {
      if let value = try? container.decode(Int.self, forKey: key) { return value }
      let value = try container.decode(Double.self, forKey: key)
      guard value.isFinite else { throw DecodingError.dataCorruptedError(forKey: key, in: container, debugDescription: "not finite") }
      // Far outside any valid value, but never a trap: `Int(1e20)` would crash. `normalized` clamps the rest.
      return Int(min(1_000_000, max(-1_000_000, value)).rounded())
    }
    above = try number(.above)
    percent = try number(.percent)
  }
}

/// What is wrong with a rule set (the strict check the CLI uses; loading config.json repairs instead, see `normalized`).
public enum RuleProblem: Error, Equatable, CustomStringConvertible, LocalizedError {
  case empty
  case tooMany
  case temperature(Int)
  case percent(Int)
  case tooClose(Int, Int)
  case decreasing(Int, Int)

  public var description: String {
    switch self {
    case .empty: return "Rules need at least one step."
    case .tooMany: return "At most \(RuleSet.maxCount) steps."
    case .temperature(let value): return "\(value)°C is outside \(RuleSet.temperatureRange.lowerBound)–\(RuleSet.temperatureRange.upperBound)°C."
    case .percent(let value): return "\(value)% is outside 0–100%."
    case .tooClose(let a, let b): return "Steps at \(a)°C and \(b)°C are closer than \(RuleSet.minGap)°C."
    case .decreasing(let a, let b): return "Speed can't drop as the temperature rises (\(a)% then \(b)%)."
    }
  }

  public var errorDescription: String? { description }
}

/// The rule set: validation, lookup and text form. Pure.
public enum RuleSet {
  public static let temperatureRange = 40...105
  public static let percentRange = 0...100
  /// Neighbouring steps are at least this many °C apart (also the hysteresis for stepping down).
  public static let minGap = 3
  public static let maxCount = 5

  /// What `config.json` is repaired to when it is loaded: out-of-range numbers are clamped, steps sorted by
  /// temperature, a step closer than `minGap` to the one before it dropped (this also removes duplicates), at most
  /// `maxCount` kept, and the speed raised to the previous step's where it would fall. nil when nothing is left,
  /// and then the agent falls back to smart mode.
  public static func normalized(_ rules: [FanRule]) -> [FanRule]? {
    var indexed: [(order: Int, rule: FanRule)] = []
    for (order, rule) in rules.enumerated() {
      indexed.append((order, FanRule(above: clamp(rule.above, temperatureRange), percent: clamp(rule.percent, percentRange))))
    }
    indexed.sort { $0.rule.above != $1.rule.above ? $0.rule.above < $1.rule.above : $0.order < $1.order }
    let clamped = indexed.map(\.rule)
    var result: [FanRule] = []
    for rule in clamped {
      if let last = result.last, rule.above - last.above < minGap { continue }
      result.append(rule)
    }
    result = Array(result.prefix(maxCount))
    var floor = 0
    for index in result.indices {
      result[index].percent = max(result[index].percent, floor)
      floor = result[index].percent
    }
    return result.isEmpty ? nil : result
  }

  /// The first thing wrong with `rules` as given (already in temperature order), or nil if they are fine.
  public static func problem(in rules: [FanRule]) -> RuleProblem? {
    guard !rules.isEmpty else { return .empty }
    guard rules.count <= maxCount else { return .tooMany }
    for rule in rules {
      if !temperatureRange.contains(rule.above) { return .temperature(rule.above) }
      if !percentRange.contains(rule.percent) { return .percent(rule.percent) }
    }
    for (a, b) in zip(rules, rules.dropFirst()) {
      if b.above - a.above < minGap { return .tooClose(a.above, b.above) }
      if b.percent < a.percent { return .decreasing(a.percent, b.percent) }
    }
    return nil
  }

  /// The step in force at `temperature`: the highest one whose threshold has been reached. nil below the first.
  public static func index(for temperature: Double, in rules: [FanRule]) -> Int? {
    rules.lastIndex { Double($0.above) <= temperature }
  }

  /// Speed of a step on one fan: the fan's own minimum plus `percent` of its range. 0 % is the minimum, not a stop
  /// (macOS only lets the fans stop while it is in charge).
  public static func rpm(percent: Int, fan: FanState) -> Double {
    let fraction = Double(clamp(percent, percentRange)) / 100
    return fan.clamp(fan.minRPM + (fan.maxRPM - fan.minRPM) * fraction)
  }

  /// "80:30,90:60,98:100".
  public static func text(_ rules: [FanRule]) -> String {
    rules.map { "\($0.above):\($0.percent)" }.joined(separator: ",")
  }

  public enum ParseError: Error, Equatable, CustomStringConvertible, LocalizedError {
    case unreadable(String)
    case problem(RuleProblem)

    public var description: String {
      switch self {
      case .unreadable(let part): return "Can't read '\(part)'. Use temperature:percent pairs, e.g. 80:30,90:60,98:100."
      case .problem(let problem): return problem.description
      }
    }

    public var errorDescription: String? { description }
  }

  /// "80:30,90:60,98:100" → steps in temperature order. "°C" and "%" are allowed after the numbers. Strict: a spec that
  /// breaks a rule is an error, not repaired.
  public static func parse(_ spec: String) throws -> [FanRule] {
    var rules: [FanRule] = []
    for part in spec.split(separator: ",", omittingEmptySubsequences: true) {
      let pieces = part.split(separator: ":", omittingEmptySubsequences: false)
      guard pieces.count == 2,
        let above = number(pieces[0], suffixes: ["°c", "c"]),
        let percent = number(pieces[1], suffixes: ["%"])
      else { throw ParseError.unreadable(part.trimmingCharacters(in: .whitespaces)) }
      rules.append(FanRule(above: above, percent: percent))
    }
    rules.sort { $0.above < $1.above }
    if let problem = problem(in: rules) { throw ParseError.problem(problem) }
    return rules
  }

  private static func number(_ text: Substring, suffixes: [String]) -> Int? {
    var value = text.trimmingCharacters(in: .whitespaces).lowercased()
    for suffix in suffixes where value.hasSuffix(suffix) {
      value = String(value.dropLast(suffix.count)).trimmingCharacters(in: .whitespaces)
      break
    }
    return Int(value)
  }

  static func clamp(_ value: Int, _ range: ClosedRange<Int>) -> Int {
    min(range.upperBound, max(range.lowerBound, value))
  }
}

/// A named starting point. The Chinese name is what the app shows; `key` is the English spelling `fan rules preset` takes too.
public struct RulePreset: Equatable, Sendable {
  public let name: String
  public let key: String
  public let rules: [FanRule]
}

public enum RulePresets {
  public static let quiet = RulePreset(
    name: "安静", key: "quiet", rules: [FanRule(above: 90, percent: 25), FanRule(above: 98, percent: 100)])
  public static let balanced = RulePreset(
    name: "均衡", key: "balanced",
    rules: [FanRule(above: 80, percent: 30), FanRule(above: 90, percent: 60), FanRule(above: 98, percent: 100)])
  public static let cool = RulePreset(
    name: "凉快", key: "cool",
    rules: [FanRule(above: 70, percent: 30), FanRule(above: 82, percent: 65), FanRule(above: 92, percent: 100)])
  /// Starts at 40 °C, so the fans never stop: they idle at 15 %.
  public static let steady = RulePreset(
    name: "持续低速", key: "steady",
    rules: [FanRule(above: 40, percent: 15), FanRule(above: 80, percent: 50), FanRule(above: 92, percent: 100)])

  /// In the order the menu shows them.
  public static let all = [quiet, balanced, cool, steady]

  /// By Chinese name or English key (any case).
  public static func named(_ text: String) -> RulePreset? {
    let wanted = text.trimmingCharacters(in: .whitespaces).lowercased()
    return all.first { $0.name == wanted || $0.key == wanted }
  }

  /// The preset these rules are exactly equal to, if any.
  public static func matching(_ rules: [FanRule]) -> RulePreset? {
    all.first { $0.rules == rules }
  }
}
