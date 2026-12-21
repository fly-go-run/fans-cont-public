import Foundation

/// The popup's "全速运行 30 分钟": a manual lease on every fan at its maximum, held by its own client name so the
/// popup can tell it from a `fan set` lease. The helper does the rest: the agent waits it out, and when the
/// lease ends (or someone releases it) the fans go back to automatic control or to macOS.
public enum FullSpeed {
  /// Client name in the helper request, and so in `Lease.client`.
  public static let client = "app-boost"
  public static let duration: TimeInterval = 30 * 60

  /// Every fan at its maximum. The helper clamps to the SMC's own limits again.
  public static func targets(for fans: [FanState]) -> [FanTarget] {
    fans.map { FanTarget(fan: $0.index, rpm: $0.maxRPM) }
  }

  public static func isFullSpeed(_ lease: Lease) -> Bool {
    lease.client == client
  }
}
