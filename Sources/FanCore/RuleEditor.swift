import Foundation

/// Editing of the custom steps, as the settings chart does it. Pure: every edit keeps the rules valid, so the
/// chart can show them while a drag is under way and write the file only on release.
///
/// A boundary that is dragged against its limit simply stops there: the neighbours are never moved or changed behind
/// the user's back. The limits are `RuleSet`'s: temperatures 40–105°C at least 3°C apart, speed never falling as the
/// temperature rises.
public struct RuleEditor: Equatable, Sendable {
  public private(set) var rules: [FanRule]

  /// Anything not valid is repaired the way config.json is when loaded; nothing left becomes "均衡".
  public init(rules: [FanRule]) {
    self.rules = RuleSet.normalized(rules) ?? RulePresets.balanced.rules
  }

  public var canAdd: Bool { rules.count < RuleSet.maxCount }
  public var canRemove: Bool { rules.count > 1 }

  // MARK: limits

  /// Where step `index` may start: 3°C clear of its neighbours, inside 40–105°C.
  public func thresholdBounds(_ index: Int) -> ClosedRange<Int> {
    let low = index > 0 ? rules[index - 1].above + RuleSet.minGap : RuleSet.temperatureRange.lowerBound
    let high = index + 1 < rules.count ? rules[index + 1].above - RuleSet.minGap : RuleSet.temperatureRange.upperBound
    return low...max(low, high)
  }

  /// The speed step `index` may have: not below the step before, not above the step after.
  public func percentBounds(_ index: Int) -> ClosedRange<Int> {
    let low = index > 0 ? rules[index - 1].percent : RuleSet.percentRange.lowerBound
    let high = index + 1 < rules.count ? rules[index + 1].percent : RuleSet.percentRange.upperBound
    return low...max(low, high)
  }

  // MARK: edits

  /// True if the value changed (it is clamped to the limits).
  @discardableResult
  public mutating func setThreshold(_ index: Int, to value: Int) -> Bool {
    guard rules.indices.contains(index) else { return false }
    let bounds = thresholdBounds(index)
    let clamped = min(bounds.upperBound, max(bounds.lowerBound, value))
    guard clamped != rules[index].above else { return false }
    rules[index].above = clamped
    return true
  }

  @discardableResult
  public mutating func setPercent(_ index: Int, to value: Int) -> Bool {
    guard rules.indices.contains(index) else { return false }
    let bounds = percentBounds(index)
    let clamped = min(bounds.upperBound, max(bounds.lowerBound, value))
    guard clamped != rules[index].percent else { return false }
    rules[index].percent = clamped
    return true
  }

  @discardableResult
  public mutating func nudgeThreshold(_ index: Int, by delta: Int) -> Bool {
    guard rules.indices.contains(index) else { return false }
    return setThreshold(index, to: rules[index].above + delta)
  }

  @discardableResult
  public mutating func nudgePercent(_ index: Int, by delta: Int) -> Bool {
    guard rules.indices.contains(index) else { return false }
    return setPercent(index, to: rules[index].percent + delta)
  }

  /// A raw percentage from a drag, snapped to 5 % (1 % with Option held) and kept in 0–100.
  public static func snapPercent(_ raw: Double, fine: Bool) -> Int {
    let value = fine ? raw.rounded() : (raw / 5).rounded() * 5
    return RuleSet.clamp(Int(value), RuleSet.percentRange)
  }

  /// A raw temperature from a drag, snapped to whole degrees.
  public static func snapTemperature(_ raw: Double) -> Int {
    RuleSet.clamp(Int(raw.rounded()), RuleSet.temperatureRange)
  }

  // MARK: add and remove

  /// The step a double-click at `temperature` would cut out, or nil when that isn't allowed: five steps already, or
  /// less than 3°C from another step. Its speed is halfway between the step it lands in and the next one (before the
  /// first step the lower one is 0 %, after the last the upper one is 100 %), rounded to 5 %.
  public func insertion(atTemperature temperature: Int) -> (index: Int, rule: FanRule)? {
    guard canAdd, RuleSet.temperatureRange.contains(temperature) else { return nil }
    let index = rules.filter { $0.above < temperature }.count
    let before = index > 0 ? rules[index - 1] : nil
    let after = index < rules.count ? rules[index] : nil
    if let before, temperature - before.above < RuleSet.minGap { return nil }
    if let after, after.above - temperature < RuleSet.minGap { return nil }
    let low = before?.percent ?? 0
    let high = after?.percent ?? 100
    let middle = Int((Double(low + high) / 2 / 5).rounded()) * 5
    return (index, FanRule(above: temperature, percent: min(high, max(low, middle))))
  }

  /// Cuts out a step at `temperature`; returns its index.
  @discardableResult
  public mutating func insert(atTemperature temperature: Int) -> Int? {
    guard let (index, rule) = insertion(atTemperature: temperature) else { return nil }
    rules.insert(rule, at: index)
    return index
  }

  /// Removes step `index` (its range goes to the step before; the first one's goes back to macOS). Not the last one.
  /// Returns the index to select afterwards.
  @discardableResult
  public mutating func remove(_ index: Int) -> Int? {
    guard canRemove, rules.indices.contains(index) else { return nil }
    rules.remove(at: index)
    return max(0, index - 1)
  }

  // MARK: typed input

  public enum InputProblem: Equatable, Sendable {
    case notANumber
    case temperatureOutOfRange
    case temperatureNeighbours(ClosedRange<Int>)
    case percentOutOfRange
    case percentNeighbours(ClosedRange<Int>)

    /// Shown right under the field: just what may be typed there.
    public var message: String {
      switch self {
      case .notANumber: return "请输入整数"
      case .temperatureOutOfRange:
        return "可填 \(RuleSet.temperatureRange.lowerBound)–\(RuleSet.temperatureRange.upperBound)°C"
      case .temperatureNeighbours(let range): return "可填 \(range.lowerBound)–\(range.upperBound)°C"
      case .percentOutOfRange: return "可填 0–100%"
      case .percentNeighbours(let range): return "可填 \(range.lowerBound)–\(range.upperBound)%"
      }
    }
  }

  /// What is wrong with the two typed numbers for step `index`, per field (nil = fine).
  public func check(index: Int, temperature: Int?, percent: Int?) -> (temperature: InputProblem?, percent: InputProblem?) {
    guard rules.indices.contains(index) else { return (.notANumber, .notANumber) }
    var temperatureProblem: InputProblem?
    if let temperature {
      if !RuleSet.temperatureRange.contains(temperature) {
        temperatureProblem = .temperatureOutOfRange
      } else if !thresholdBounds(index).contains(temperature) {
        temperatureProblem = .temperatureNeighbours(thresholdBounds(index))
      }
    } else {
      temperatureProblem = .notANumber
    }
    var percentProblem: InputProblem?
    if let percent {
      if !RuleSet.percentRange.contains(percent) {
        percentProblem = .percentOutOfRange
      } else if !percentBounds(index).contains(percent) {
        percentProblem = .percentNeighbours(percentBounds(index))
      }
    } else {
      percentProblem = .notANumber
    }
    return (temperatureProblem, percentProblem)
  }

  /// Sets both typed numbers, or nothing at all if either breaks a limit.
  @discardableResult
  public mutating func apply(index: Int, temperature: Int?, percent: Int?) -> Bool {
    let found = check(index: index, temperature: temperature, percent: percent)
    guard found.temperature == nil, found.percent == nil, let temperature, let percent else { return false }
    rules[index].above = temperature
    rules[index].percent = percent
    return true
  }
}

/// Wording of the chart for VoiceOver and the readouts. Chinese, as the rest of the interface.
public enum RuleChartText {
  /// "第 2 档，90 度起，转速 60%".
  public static func segmentLabel(index: Int, rule: FanRule) -> String {
    "第 \(index + 1) 档，\(rule.above) 度起，转速 \(rule.percent)%"
  }

  /// The label next to the "now" marker: "73°C · 风扇 30%" or "73°C · 交给 macOS". nil without a reading.
  public static func nowLabel(temperature: Double?, rulePercent: Int?) -> String? {
    guard let temperature else { return nil }
    let degrees = Int(temperature.rounded())
    return rulePercent.map { "\(degrees)°C · 风扇 \($0)%" } ?? "\(degrees)°C · 交给 macOS"
  }

  /// The preview button: "试听 5 秒", and while it runs the action it now has: "停止试听（4）".
  public static func previewTitle(remaining: Int?) -> String {
    remaining.map { "停止试听（\($0)）" } ?? "试听 \(Int(RulePreview.duration)) 秒"
  }

  /// The preset menu's title: the preset's name when the rules are exactly one of them, else "自定义".
  public static func presetTitle(for rules: [FanRule]) -> String {
    RulePresets.matching(rules)?.name ?? "自定义"
  }
}
