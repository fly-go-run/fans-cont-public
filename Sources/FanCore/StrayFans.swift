import Foundation

/// Fans left in manual mode by a program that has since quit, with only its background component still around
/// (Macs Fan Control's root helper stays resident long after the app is closed). Nobody steers those fans, and
/// FansCont only takes them over when it is hot, so they would sit at a fixed speed while the popup says
/// "风扇由 macOS 控制". The agent hands them back instead.
///
/// Pure bookkeeping: the agent feeds it one `check` per tick while it holds nothing.
public struct StrayFanCleanup: Sendable {
  /// At least this long between attempts. A failed release is retried by the helper itself.
  public var interval: TimeInterval = 30
  /// After our own release a fan's mode reads manual for a few seconds; not a leftover.
  public var releaseGrace: TimeInterval = 15

  /// With automatic speed-up off the agent keeps away from the hardware; it looks at the fans' mode this
  /// often, and only scans for programs when it finds one in manual mode.
  public var lookInterval: TimeInterval = 30

  private var lastAttempt: Date?
  private var lastLook: Date?

  public init() {}

  /// While automatic speed-up is off: is it time to read the fans' modes again?
  public mutating func shouldLookWhileOff(now: Date) -> Bool {
    if let lastLook, now.timeIntervalSince(lastLook) < lookInterval { return false }
    lastLook = now
    return true
  }

  /// The leftover component's name when the fans should be handed back now, else nil.
  /// `processes` is only called when everything else points to a leftover (a scan is not free).
  /// - Parameters:
  ///   - holding: the agent holds the fans (its own lease).
  ///   - manualHold: someone else's manual setting (`fan set`, full speed) is known to hold them.
  ///   - lastOwnRelease: when the agent last released the fans itself.
  public mutating func check(
    now: Date, fans: [FanState], holding: Bool, manualHold: Bool, lastOwnRelease: Date?,
    processes: () -> [ConflictingProcess]
  ) -> String? {
    guard !holding, !manualHold, fans.contains(where: { $0.mode == .manual }) else { return nil }
    if let lastOwnRelease, now.timeIntervalSince(lastOwnRelease) < releaseGrace { return nil }
    if let lastAttempt, now.timeIntervalSince(lastAttempt) < interval { return nil }
    // Only a known program's component, with no app running and nothing unknown: that is a leftover.
    // With an app or an unknown component around, the fans may well be theirs.
    let found = processes()
    guard let first = found.first, found.allSatisfy({ $0.kind == .helper && $0.isKnown }) else { return nil }
    lastAttempt = now
    return first.displayName
  }
}
