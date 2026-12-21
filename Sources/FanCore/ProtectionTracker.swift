import Foundation

/// Follows the helper's thermal protection cooldown from the agent's side.
///
/// When the hottest sensor stays at the hard limit, the helper hands the fans back and refuses new leases
/// for a while. The agent only learns about it from the refusal: `HelperResponse.cooldownUntil` is set while
/// the cooldown runs. One cooldown means one event, however often the agent asks again.
public struct ProtectionTracker: Sendable {
  public private(set) var until: Date?
  private var reported: Date?

  public init() {}

  /// Feed every helper response (nil while the response carries no cooldown). Returns true when it shows a
  /// cooldown that hasn't been reported yet: the caller records one `protection` event.
  public mutating func observe(cooldownUntil: Date?, now: Date) -> Bool {
    guard let cooldownUntil, cooldownUntil > now else { return false }
    until = cooldownUntil
    // The helper keeps one fixed end time per cooldown, but it travels as ISO 8601 (whole seconds).
    if let reported, abs(reported.timeIntervalSince(cooldownUntil)) < 1 { return false }
    reported = cooldownUntil
    return true
  }

  /// The end of the cooldown while it still runs, for state.json. Clears itself afterwards.
  public mutating func active(now: Date) -> Date? {
    if let until, until <= now { self.until = nil }
    return until
  }
}
