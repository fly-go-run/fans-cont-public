/// Bundle identifiers and code-signing requirements shared by every process.
/// `scripts/build-app.sh` reads TEAM_ID / BUNDLE_ID from here, so change them only in this file.
public enum Identity {
  public static let teamID = "YOURTEAMID"
  public static let bundleID = "com.liuxu.fanscont"
  public static let cliID = "com.liuxu.fanscont.cli"
  public static let helperID = "com.liuxu.fanscont.helper"
  public static let agentID = "com.liuxu.fanscont.agent"

  /// Client name the agent uses in helper requests. Leases from any other client are manual
  /// overrides and win over the agent until they end.
  public static let agentClient = "agent"

  /// launchd label and Mach service name of the root helper.
  public static let helperMachService = helperID
  public static let helperPlistName = "\(helperID).plist"
  public static let agentPlistName = "\(agentID).plist"

  /// Who may talk to the helper: our app, CLI and agent, signed by our team.
  public static let clientRequirement =
    #"anchor apple generic and certificate leaf[subject.OU] = "\#(teamID)" and (identifier "\#(bundleID)" or identifier "\#(cliID)" or identifier "\#(agentID)")"#

  /// What clients accept as the helper.
  public static let helperRequirement =
    #"anchor apple generic and certificate leaf[subject.OU] = "\#(teamID)" and identifier "\#(helperID)""#
}
