import Foundation

/// Who may replace or release whose lease, decided in one place and enforced by the helper, where the check and the
/// action can't be separated by another client's request. Clients are told apart by their request's `client` name.
public enum LeasePolicy {
  /// A preview ("试听") is a guest: it may start when nothing holds the fans, when the agent does (then it never
  /// goes below the agent's speed), or when it is itself renewing. A manual setting (`fan set`, "全速运行") has priority.
  public static func mayTakeOver(client: String, from holder: String?) -> Bool {
    guard let holder else { return true }
    guard client == RulePreview.client else { return true }
    return holder == Identity.agentClient || holder == RulePreview.client
  }

  /// The preview never speeds the agent's lease down: its targets are the minimum.
  public static func floorsAtAgentLease(client: String) -> Bool {
    client == RulePreview.client
  }

  /// A release that only lets go of the requester's own lease: always for a preview (cancelling it must never end
  /// someone else's setting), otherwise when the request asks.
  public static func releasesOnlyOwn(_ request: HelperRequest) -> Bool {
    request.onlyIfOwner == true || request.client == RulePreview.client
  }
}
