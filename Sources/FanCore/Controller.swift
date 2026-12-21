import Foundation

/// Tunable constants of the control loop. Temperatures in °C, times in seconds.
public struct Tuning: Codable, Equatable, Sendable {
  /// EWMA time constants for the control temperature and for its trend.
  public var smoothing: Double = 6
  public var trendSmoothing: Double = 30
  /// Look this far ahead along the trend when deciding to speed up (never to slow down),
  /// but never add more than `maxLead` — a load spike shouldn't jump several levels at once.
  public var lookahead: Double = 10
  public var maxLead: Double = 3

  /// At bias 0: start helping at `engage`, reach the speed cap at `full`.
  public var engage: Double = 92
  public var full: Double = 108
  /// How far one unit of bias moves both points (quieter = later).
  public var biasShift: Double = 6

  /// Hand back to macOS once the smoothed temperature stays below `engage - releaseMargin` this long.
  public var releaseMargin: Double = 6
  public var releaseDwell: Double = 45

  /// Number of fan levels while engaged. Few levels = few audible changes.
  public var levels: Int = 6
  /// Step down only after the temperature has been this much below the current level's band for `downDwell`.
  public var downHysteresis: Double = 4
  public var downDwell: Double = 40

  /// Highest fraction of the fan's range we use, at bias -1 / 0 / +1 (interpolated).
  public var capQuiet: Double = 0.4
  public var capBalanced: Double = 0.6
  public var capCool: Double = 1.0

  /// RPM slew limits so speed changes are gradual.
  public var rampUp: Double = 120
  public var rampDown: Double = 50

  /// Custom rules: step down a rule only when this far below its threshold (and for `downDwell`), and hand back to macOS
  /// this far below the first threshold (for `releaseDwell`). Same as the minimum gap between thresholds.
  public var ruleHysteresis: Double = Double(RuleSet.minGap)

  public init() {}

  func engageAt(bias: Double) -> Double { engage - biasShift * bias }
  func fullAt(bias: Double) -> Double { full - biasShift * bias }

  func cap(bias: Double) -> Double {
    bias < 0 ? capBalanced + (capBalanced - capQuiet) * bias : capBalanced + (capCool - capBalanced) * bias
  }
}

public struct ControlInput: Sendable {
  public let time: Date
  /// Control temperature for this tick (see `ControlSignal`), nil if unreadable.
  public let temperature: Double?
  public let fans: [FanState]
  public let bias: Double
  /// The user's steps. nil = smart mode (`bias` applies); with steps, `bias` is ignored.
  public let rules: [FanRule]?

  public init(time: Date, temperature: Double?, fans: [FanState], bias: Double, rules: [FanRule]? = nil) {
    self.time = time
    self.temperature = temperature
    self.fans = fans
    self.bias = bias
    self.rules = rules?.isEmpty == true ? nil : rules
  }
}

public struct ControlOutput: Equatable, Sendable {
  /// nil = leave the fans to macOS.
  public let targets: [FanTarget]?
  public let level: Int?
  public let temperature: Double?
  /// °C per minute.
  public let trend: Double?
  public let reason: String
  /// Rules mode: the step in force while the fans are driven (nil while easing down, or left to macOS).
  public var rule: FanRule?
}

/// The automatic control loop. Pure: feed it one `ControlInput` per tick, it returns what to do.
public final class Controller {
  public let tuning: Tuning

  private var smoothed: Double?
  private var slope: Double = 0  // °C per second
  private var lastTime: Date?
  private var lastSeen: Date?

  /// Smart mode: 1...levels while engaged. Rules mode: the number of the step in force (1 = the first).
  public private(set) var level: Int?
  /// The rules `level` refers to (nil = smart levels), to notice a change of mode or of steps.
  private var rulesInUse: [FanRule]?
  private var coolSince: Date?
  private var lowerSince: Date?
  private var commanded: [Int: Double] = [:]

  public init(tuning: Tuning = Tuning()) {
    self.tuning = tuning
  }

  public var isEngaged: Bool { level != nil }

  /// Forget the engaged state, e.g. after the helper released the fans for us (sleep, protection).
  public func disengage() {
    level = nil
    rulesInUse = nil
    coolSince = nil
    lowerSince = nil
    commanded = [:]
  }

  /// Forget everything, including the smoothed temperature and its trend. For when the old readings are
  /// meaningless, e.g. after the Mac slept: a long gap would otherwise skew the first smoothing step.
  public func reset() {
    disengage()
    smoothed = nil
    slope = 0
    lastTime = nil
    lastSeen = nil
  }

  public func step(_ input: ControlInput) -> ControlOutput {
    let now = input.time
    let dt = lastTime.map { max(0.1, min(10, now.timeIntervalSince($0))) } ?? 1
    lastTime = now

    guard let raw = input.temperature else {
      // Sensors unreadable: keep the last decision briefly, then give up.
      if let lastSeen, now.timeIntervalSince(lastSeen) < 10, let level {
        return output(level: level, input: input, dt: dt, reason: "sensor read failed, holding level \(level)")
      }
      disengage()
      return ControlOutput(targets: nil, level: nil, temperature: smoothed, trend: nil, reason: "sensors unreadable — left to macOS")
    }
    lastSeen = now

    // Smooth the temperature and its trend.
    if let previous = smoothed {
      let alpha = 1 - exp(-dt / tuning.smoothing)
      let next = previous + alpha * (raw - previous)
      let beta = 1 - exp(-dt / tuning.trendSmoothing)
      slope += beta * ((next - previous) / dt - slope)
      smoothed = next
    } else {
      smoothed = raw
    }
    let temp = smoothed!
    let predicted = temp + min(tuning.maxLead, max(0, slope) * tuning.lookahead)

    if let rules = input.rules {
      return stepRules(input, rules: rules, temperature: temp, predicted: predicted, dt: dt)
    }
    adoptRules(nil, temperature: temp, bias: input.bias)

    let engageAt = tuning.engageAt(bias: input.bias)
    let fullAt = tuning.fullAt(bias: input.bias)
    let wanted = levelFor(predicted, engageAt: engageAt, fullAt: fullAt)

    guard let current = level else {
      guard wanted > 0 else {
        return ControlOutput(
          targets: nil, level: nil, temperature: temp, trend: slope * 60,
          reason: String(format: "%.0f°C, below %.0f°C — left to macOS", temp, engageAt))
      }
      level = wanted
      coolSince = nil
      lowerSince = nil
      let why = predicted > temp + 1
        ? String(format: "%.0f°C rising %.1f°C/min — started helping at level %d", temp, slope * 60, wanted)
        : String(format: "%.0f°C — started helping at level %d", temp, wanted)
      return output(level: wanted, input: input, dt: dt, reason: why)
    }

    // Release back to macOS after a sustained cool period. Ease the fans down to their minimum
    // first, so the handover isn't a sudden drop in noise.
    if temp < engageAt - tuning.releaseMargin {
      coolSince = coolSince ?? now
      if now.timeIntervalSince(coolSince!) >= tuning.releaseDwell {
        let atMinimum = input.fans.allSatisfy { (commanded[$0.index] ?? 0) <= $0.minRPM + 1 }
        guard atMinimum else {
          return output(level: 0, input: input, dt: dt,
            reason: String(format: "%.0f°C — easing fans down before handing back to macOS", temp))
        }
        disengage()
        return ControlOutput(
          targets: nil, level: nil, temperature: temp, trend: slope * 60,
          reason: String(format: "%.0f°C for %.0fs — handed back to macOS", temp, tuning.releaseDwell))
      }
    } else {
      coolSince = nil
    }

    if wanted > current {
      level = wanted
      lowerSince = nil
      return output(level: wanted, input: input, dt: dt,
        reason: String(format: "%.0f°C%@ — up to level %d", temp, trendText, wanted))
    }

    // Step down one level at a time, only when clearly cooler for a while.
    let lowerWithMargin = levelFor(temp + tuning.downHysteresis, engageAt: engageAt, fullAt: fullAt)
    if lowerWithMargin < current, current > 1 {
      lowerSince = lowerSince ?? now
      if now.timeIntervalSince(lowerSince!) >= tuning.downDwell {
        level = current - 1
        lowerSince = now
        return output(level: current - 1, input: input, dt: dt,
          reason: String(format: "%.0f°C%@ — down to level %d", temp, trendText, current - 1))
      }
    } else {
      lowerSince = nil
    }

    return output(level: current, input: input, dt: dt,
      reason: String(format: "%.0f°C%@ — holding level %d", temp, trendText, current))
  }

  /// 0 = not needed, 1...levels while engaged.
  func levelFor(_ temperature: Double, engageAt: Double, fullAt: Double) -> Int {
    guard temperature >= engageAt else { return 0 }
    let fraction = (temperature - engageAt) / max(1, fullAt - engageAt)
    return min(tuning.levels, max(1, Int((fraction * Double(tuning.levels)).rounded(.down)) + 1))
  }

  /// RPM for a level on a given fan, before slew limiting.
  func rpm(level: Int, fan: FanState, bias: Double) -> Double {
    let fraction = tuning.cap(bias: bias) * Double(level) / Double(tuning.levels)
    return fan.minRPM + (fan.maxRPM - fan.minRPM) * fraction
  }

  /// RPM for a rule number (1-based; 0 = the minimum, while easing down).
  func rpm(rule number: Int, of rules: [FanRule], fan: FanState) -> Double {
    guard number >= 1, let rule = rules[safe: min(number, rules.count) - 1] else { return fan.minRPM }
    return RuleSet.rpm(percent: rule.percent, fan: fan)
  }

  private var trendText: String {
    let perMinute = slope * 60
    if perMinute > 1 { return String(format: " rising %.1f°C/min", perMinute) }
    if perMinute < -1 { return String(format: " falling %.1f°C/min", -perMinute) }
    return ""
  }

  private func output(level: Int, input: ControlInput, dt: Double, reason: String) -> ControlOutput {
    let rule = input.rules.flatMap { rules in level >= 1 ? rules[safe: min(level, rules.count) - 1] : nil }
    let targets = input.fans.map { fan -> FanTarget in
      let goal = input.rules.map { rpm(rule: level, of: $0, fan: fan) } ?? rpm(level: level, fan: fan, bias: input.bias)
      // First command starts from what the fan is doing now, so taking over is smooth too.
      let from = commanded[fan.index] ?? max(fan.minRPM, fan.actualRPM)
      let step = goal > from ? min(goal - from, tuning.rampUp * dt) : max(goal - from, -tuning.rampDown * dt)
      let next = fan.clamp(from + step)
      commanded[fan.index] = next
      return FanTarget(fan: fan.index, rpm: next.rounded())
    }
    return ControlOutput(targets: targets, level: level, temperature: smoothed, trend: slope * 60, reason: reason, rule: rule)
  }

  // MARK: custom rules

  /// The rules path of `step`. Same smoothing and the same few safety nets as the levels: only the way a temperature
  /// maps to a speed differs. The step in force is the highest one whose threshold the (smoothed) temperature has
  /// reached; speeding up is immediate (and may look a little ahead), slowing down takes `downDwell` seconds more than
  /// `ruleHysteresis` below the threshold and goes one step at a time, and below the first step by that margin for
  /// `releaseDwell` the fans ease to their minimum and go back to macOS.
  private func stepRules(_ input: ControlInput, rules: [FanRule], temperature temp: Double, predicted: Double, dt: Double) -> ControlOutput {
    let now = input.time
    adoptRules(rules, temperature: temp, bias: input.bias)
    let wanted = RuleSet.index(for: predicted, in: rules).map { $0 + 1 }

    guard let current = level else {
      guard let wanted else {
        return ControlOutput(
          targets: nil, level: nil, temperature: temp, trend: slope * 60,
          reason: String(format: "%.0f°C, below %d°C — left to macOS", temp, rules[0].above))
      }
      level = wanted
      coolSince = nil
      lowerSince = nil
      return output(level: wanted, input: input, dt: dt, reason: ruleReason(temp, rules, wanted))
    }

    // Hand back after a sustained cool period, easing down to the minimum first (as the levels do).
    if temp < Double(rules[0].above) - tuning.ruleHysteresis {
      coolSince = coolSince ?? now
      if now.timeIntervalSince(coolSince!) >= tuning.releaseDwell {
        let atMinimum = input.fans.allSatisfy { (commanded[$0.index] ?? 0) <= $0.minRPM + 1 }
        guard atMinimum else {
          return output(level: 0, input: input, dt: dt,
            reason: String(format: "%.0f°C — easing fans down before handing back to macOS", temp))
        }
        disengage()
        return ControlOutput(
          targets: nil, level: nil, temperature: temp, trend: slope * 60,
          reason: String(format: "%.0f°C for %.0fs — handed back to macOS", temp, tuning.releaseDwell))
      }
    } else {
      coolSince = nil
    }

    if let wanted, wanted > current {
      level = wanted
      lowerSince = nil
      return output(level: wanted, input: input, dt: dt, reason: ruleReason(temp, rules, wanted))
    }

    if current > 1, temp < Double(rules[current - 1].above) - tuning.ruleHysteresis {
      lowerSince = lowerSince ?? now
      if now.timeIntervalSince(lowerSince!) >= tuning.downDwell {
        level = current - 1
        lowerSince = now
        return output(level: current - 1, input: input, dt: dt,
          reason: String(format: "%.0f°C, below %.0f°C for %.0fs — ", temp, Double(rules[current - 1].above) - tuning.ruleHysteresis, tuning.downDwell)
            + "down to " + ruleName(rules, current - 1))
      }
    } else {
      lowerSince = nil
    }

    let threshold = rules[current - 1].above
    let why = temp >= Double(threshold)
      ? ruleReason(temp, rules, current)
      : String(format: "%.0f°C, within %.0f°C of %d°C — holding ", temp, tuning.ruleHysteresis, threshold) + ruleName(rules, current)
    return output(level: current, input: input, dt: dt, reason: why)
  }

  /// "rule 2 of 3 (60%)".
  private func ruleName(_ rules: [FanRule], _ number: Int) -> String {
    "rule \(number) of \(rules.count) (\(rules[number - 1].percent)%)"
  }

  /// "91°C ≥ 90°C — rule 2 of 3 (60%)".
  private func ruleReason(_ temp: Double, _ rules: [FanRule], _ number: Int) -> String {
    String(format: "%.0f°C ≥ %d°C — ", temp, rules[number - 1].above) + ruleName(rules, number)
  }

  /// A change of mode or of the steps while the fans are held: keep the commanded speeds (so the next step is still
  /// slew-limited) and re-map the level onto the new scheme, at once and without a dwell.
  private func adoptRules(_ rules: [FanRule]?, temperature temp: Double, bias: Double) {
    defer { rulesInUse = rules }
    guard level != nil, rules != rulesInUse else { return }
    lowerSince = nil
    if let rules {
      level = max(1, (RuleSet.index(for: temp, in: rules) ?? 0) + 1)
    } else {
      let engageAt = tuning.engageAt(bias: bias)
      level = max(1, levelFor(temp, engageAt: engageAt, fullAt: tuning.fullAt(bias: bias)))
    }
  }
}

extension Array {
  fileprivate subscript(safe index: Int) -> Element? {
    indices.contains(index) ? self[index] : nil
  }
}
