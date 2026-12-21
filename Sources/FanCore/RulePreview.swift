import Foundation

/// The settings window's "试听 5 秒": a short manual lease on every fan at the speed of the selected step, held by its
/// own client name so the agent and the popup can tell it from `fan set` and from "全速运行".
///
/// It never slows the fans down: the helper takes the larger of the preview's speed and the agent's current lease per
/// fan (so a climbing target isn't cut), and refuses a preview while a manual or full-speed lease is held (`LeasePolicy`).
/// When the lease ends or is cancelled the agent takes over again from what the fans are actually doing
/// and its usual slew limits (up 120, down 50 rpm/s) ease them to the target, so the end of a preview is as gentle as
/// any other change of speed.
public enum RulePreview {
  /// Client name in the helper request, and so in `Lease.client`.
  public static let client = "app-preview"
  public static let duration: TimeInterval = 5

  /// Every fan at `percent` of its own range.
  public static func targets(for fans: [FanState], percent: Int) -> [FanTarget] {
    fans.map { FanTarget(fan: $0.index, rpm: RuleSet.rpm(percent: percent, fan: $0).rounded()) }
  }

  /// `targets`, but no fan below `floor` (the agent's lease at the moment the preview starts). The helper does this,
  /// where the agent's lease can't change under it; the app doesn't know a target that moves every second.
  public static func raised(_ targets: [FanTarget], toAtLeast floor: [FanTarget]) -> [FanTarget] {
    targets.map { target in
      FanTarget(fan: target.fan, rpm: max(target.rpm, floor.first { $0.fan == target.fan }?.rpm ?? 0))
    }
  }

  public static func isPreview(_ lease: Lease) -> Bool {
    lease.client == client
  }
}
