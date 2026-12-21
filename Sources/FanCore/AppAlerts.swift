import Foundation

/// Decides which system notifications the agent's state.json calls for. Pure: the app feeds it every
/// reading and shows whatever comes back.
///
/// - Thermal protection: one alert per `cooldownUntil` value.
/// - Fan fault: one alert when a fan newly appears in `fanFault`. Clearing forgets it, so it can come back.
/// - Nothing is reported for what was already going on at the first reading.
public struct AlertTracker: Sendable {
  public enum Alert: Equatable, Sendable {
    /// The helper handed the fans back to macOS and refuses leases until `until`.
    case protection(until: Date)
    /// Fan indexes, 0-based as in state.json.
    case fanFault([Int])

    public var title: String {
      switch self {
      case .protection: return "过热保护已触发"
      case .fanFault(let indexes): return MenuStatus.fanFaultText(indexes, fanCount: nil)
      }
    }

    /// `now` is when the notification is shown, so the time left is accurate.
    public func body(now: Date) -> String {
      switch self {
      case .protection(let until):
        return "风扇已交给 macOS 散热，\(MenuStatus.recoveryText(until.timeIntervalSince(now)))"
      case .fanFault:
        return "如果反复出现，请检查散热或联系售后。"
      }
    }
  }

  /// Two `cooldownUntil` values closer than this are the same event (the file keeps whole seconds).
  static let sameEventTolerance: TimeInterval = 1.5

  private var primed = false
  private var seenCooldown: Date?
  private var seenFaults: Set<Int> = []

  public init() {}

  /// `state` is nil when the agent isn't running or state.json couldn't be read; that changes nothing,
  /// so a hiccup can't make an old event look new.
  public mutating func update(state: AgentState?, now: Date) -> [Alert] {
    guard let state else { return [] }
    var alerts: [Alert] = []

    var cooldown: Date?
    if let until = state.cooldownUntil, until > now { cooldown = until }
    if let until = cooldown {
      let known = seenCooldown.map { abs($0.timeIntervalSince(until)) <= Self.sameEventTolerance } ?? false
      if primed, !known { alerts.append(.protection(until: until)) }
      seenCooldown = until
    }

    let faults = Set(state.fanFault ?? [])
    if primed, !faults.isSubset(of: seenFaults) {
      alerts.append(.fanFault(faults.sorted()))
    }
    seenFaults = faults

    primed = true
    return alerts
  }
}
