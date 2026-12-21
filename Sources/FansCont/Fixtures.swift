import FanCore
import Foundation

/// Fixed fake data for the `render` command. Goes through the same `MenuStatus.make` as the real app.
extension Renderer {
  private static let now = Date(timeIntervalSince1970: 1_800_000_000)

  private static func state(
    _ mode: AgentState.Mode, level: Int? = nil, temperature: Double?, trend: Double? = 0, bias: Double = 0,
    cooldown: TimeInterval? = nil, faults: [Int]? = nil, rule: FanRule? = nil
  ) -> AgentState {
    AgentState(
      updatedAt: now, mode: mode, reason: "", temperature: temperature, trend: trend, level: level, targets: nil,
      bias: bias, pid: 1, cooldownUntil: cooldown.map { now.addingTimeInterval($0) }, fanFault: faults,
      adjust: rule == nil ? nil : .rules, rule: rule)
  }

  private static func live(
    _ temperature: Double, _ rpm: [Int], helper: Bool = true, cooldown: TimeInterval? = nil,
    lease: TimeInterval? = nil, fullSpeed: Bool = false, conflicts: [String] = [], helpers: [String] = [],
    otherHolds: Bool = false, manual: Bool = false
  ) -> StatusInput.Live {
    StatusInput.Live(
      temperature: temperature, fanRPM: rpm, helperAvailable: helper,
      cooldownUntil: cooldown.map { now.addingTimeInterval($0) },
      manualLeaseUntil: lease.map { now.addingTimeInterval($0) }, manualLeaseIsFullSpeed: fullSpeed,
      conflicts: conflicts, helpers: helpers, otherHoldsFans: otherHolds, fansManual: manual || otherHolds)
  }

  private static func input(
    auto: Bool = true, bias: Double = 0, mode: AdjustMode = .smart, state: AgentState?, running: Bool = true,
    approval: Bool = false, canRestart: Bool = false, saveFailed: Bool = false, live: StatusInput.Live? = nil
  ) -> StatusInput {
    StatusInput(
      now: now, auto: auto, bias: bias, mode: mode, state: state, agentRunning: running, needsApproval: approval,
      canRestartServices: canRestart, saveFailed: saveFailed, live: live)
  }

  static let fixtures: [Fixture] = [
    Fixture(
      file: "01-system-fans-stopped",
      input: input(state: state(.system, temperature: 52.4, trend: -0.5), live: live(52.4, [0, 0]))),
    Fixture(
      file: "02-system-fans-running",
      input: input(state: state(.system, temperature: 61.4), live: live(61.4, [1800, 1800]))),
    Fixture(
      file: "03-auto-off",
      input: input(auto: false, state: state(.off, temperature: nil), live: live(64.0, [1350, 1458]))),
    Fixture(
      file: "04-speeding-up",
      input: input(
        state: state(.holding, level: 2, temperature: 88.0, trend: 4.1), live: live(88.0, [3157, 3409]))),
    Fixture(
      file: "05-top-step",
      input: input(
        bias: 0.5, state: state(.holding, level: 6, temperature: 106.8, trend: 2.3, bias: 0.5),
        live: live(106.8, [4700, 5090]))),
    Fixture(
      file: "06-easing-down",
      input: input(
        bias: -0.5, state: state(.holding, level: 0, temperature: 81.6, trend: -3.2, bias: -0.5),
        live: live(81.6, [1560, 1670]))),
    Fixture(
      file: "07-manual-12min",
      input: input(state: state(.override, temperature: 74.0), live: live(74.0, [3000, 3000], lease: 12 * 60 - 12))),
    Fixture(
      file: "08-manual-no-expiry-known",
      input: input(state: state(.override, temperature: 74.0))),
    Fixture(
      file: "09-full-speed-28min",
      input: input(
        state: state(.override, temperature: 74.0),
        live: live(74.0, [4900, 5300], lease: 28 * 60 - 20, fullSpeed: true))),
    Fixture(
      file: "10-needs-approval",
      input: input(state: nil, running: false, approval: true, live: live(66.0, [1350, 1458]))),
    Fixture(
      file: "11-services-down",
      input: input(state: nil, running: false, canRestart: true, live: live(72.0, [1350, 1458]))),
    Fixture(
      file: "12-helper-unreachable",
      input: input(
        state: state(.error, temperature: 95.0, trend: 1), canRestart: true,
        live: live(95.0, [1350, 1458], helper: false))),
    Fixture(
      file: "13-services-down-from-build-folder",
      input: input(state: nil, running: false, canRestart: false, live: live(72.0, [1350, 1458]))),
    Fixture(
      file: "14-protection-cooldown",
      input: input(
        state: state(.error, temperature: 96.0, trend: 0), live: live(96.0, [1350, 1458], cooldown: 3 * 60 - 5))),
    Fixture(
      file: "15-cooldown-under-a-minute-from-state",
      input: input(state: state(.error, temperature: 108.0, trend: 0, cooldown: 50))),
    Fixture(
      file: "16-fan-fault-fan2",
      input: input(
        state: state(.holding, level: 3, temperature: 98.0, trend: 1, faults: [1]),
        live: live(98.0, [3200, 0]))),
    Fixture(
      file: "17-fan-fault-while-system",
      input: input(
        state: state(.system, temperature: 70.0, faults: [0, 1]), live: live(70.0, [0, 0]))),
    Fixture(
      file: "18-other-program-running",
      input: input(
        state: state(.system, temperature: 74.0), live: live(74.0, [1350, 1458], conflicts: ["Macs Fan Control"]))),
    Fixture(
      file: "19-several-programs-running",
      input: input(
        state: state(.system, temperature: 74.0),
        live: live(74.0, [1350, 1458], conflicts: ["TG Pro", "Stats"]))),
    Fixture(
      file: "20-other-program-holds-fans",
      input: input(
        state: state(.error, temperature: 74.0, trend: 1),
        live: live(74.0, [2400, 2410], conflicts: ["Macs Fan Control"], otherHolds: true))),
    Fixture(
      file: "21-unknown-program-holds-fans",
      input: input(state: state(.system, temperature: 74.0), live: live(74.0, [2400, 2410], otherHolds: true))),
    Fixture(
      file: "22-other-program-holds-fans-switch-off",
      input: input(
        auto: false, state: state(.off, temperature: nil),
        live: live(74.0, [2400, 2410], conflicts: ["Macs Fan Control"], otherHolds: true))),
    Fixture(
      file: "23-services-down-while-other-holds",
      input: input(
        state: nil, running: false, canRestart: true,
        live: live(74.0, [2400, 2410], conflicts: ["Macs Fan Control"], otherHolds: true))),
    Fixture(
      file: "24-control-failed",
      input: input(state: state(.error, temperature: 74.0, trend: 0), live: live(74.0, [0, 0]))),
    Fixture(
      file: "25-save-failed",
      input: input(state: state(.system, temperature: 70.0), saveFailed: true, live: live(70.0, [1350, 1458]))),
    Fixture(
      file: "26-save-failed-while-paused",
      input: input(
        state: state(.system, temperature: 74.0), saveFailed: true,
        live: live(74.0, [1350, 1458], conflicts: ["Macs Fan Control"]))),
    Fixture(
      file: "27-rules-speeding-up",
      input: input(
        mode: .rules,
        state: state(.holding, level: 2, temperature: 91.0, trend: 1.2, rule: FanRule(above: 90, percent: 60)),
        live: live(91.0, [3409, 3680]))),
    Fixture(
      file: "28-rules-left-to-macos",
      input: input(mode: .rules, state: state(.system, temperature: 73.0), live: live(73.0, [0, 0]))),
    Fixture(
      file: "29-rules-easing-down",
      input: input(
        mode: .rules, state: state(.holding, level: 0, temperature: 76.0, trend: -2), live: live(76.0, [1890, 2010]))),
  ]

  struct SettingsFixture {
    let file: String
    let model: SettingsModel
  }

  private static let fiveSteps = [
    FanRule(above: 40, percent: 15), FanRule(above: 58, percent: 25), FanRule(above: 72, percent: 40),
    FanRule(above: 86, percent: 65), FanRule(above: 96, percent: 100),
  ]

  /// Chart width in the 420 pt window (see `chartSize`), for placing the pointer in the hover and drag screenshots.
  static let chartSize = CGSize(width: 360, height: 190)

  static let settingsFixtures: [SettingsFixture] = [
    SettingsFixture(file: "30-settings", model: SettingsModel(loginItem: .on, showsTemperature: true)),
    SettingsFixture(file: "31-settings-login-off", model: SettingsModel(loginItem: .off)),
    SettingsFixture(file: "32-settings-login-needs-approval", model: SettingsModel(loginItem: .needsApproval)),
    SettingsFixture(
      file: "33-settings-notifications-denied",
      model: SettingsModel(loginItem: .on, notifies: true, notificationsDenied: true)),
    SettingsFixture(file: "34-settings-desktop-mac", model: SettingsModel(loginItem: .on, hasBattery: false)),
    SettingsFixture(
      file: "35-settings-rules-balanced",
      model: SettingsModel(
        loginItem: .on, mode: .rules, rules: RulePresets.balanced.rules,
        reading: SettingsModel.Now(temperature: 84, rulePercent: 30))),
    SettingsFixture(
      file: "36-settings-rules-five-selected-preview",
      model: SettingsModel(
        loginItem: .on, mode: .rules, rules: fiveSteps, selection: 2,
        reading: SettingsModel.Now(temperature: 78, rulePercent: 40), canPreview: true)),
    SettingsFixture(
      file: "37-settings-rules-hover-top-edge",
      model: SettingsModel(
        loginItem: .on, mode: .rules, rules: RulePresets.balanced.rules,
        reading: SettingsModel.Now(temperature: 84, rulePercent: 30),
        chartFixture: RuleChartState(
          rules: RulePresets.balanced.rules, hover: .top(1), pointer: hoverPoint(.top(1), RulePresets.balanced.rules)))),
    SettingsFixture(
      file: "38-settings-rules-dragging-top-edge",
      model: SettingsModel(
        loginItem: .on, mode: .rules, rules: RulePresets.balanced.rules, selection: 1,
        reading: SettingsModel.Now(temperature: 84, rulePercent: 30),
        chartFixture: RuleChartState(
          rules: RulePresets.balanced.rules, selection: 1, drag: RuleChartState.Drag(kind: .top, index: 1),
          pointer: hoverPoint(.top(1), RulePresets.balanced.rules)))),
    SettingsFixture(
      file: "39-settings-rules-dragging-boundary",
      model: SettingsModel(
        loginItem: .on, mode: .rules, rules: RulePresets.balanced.rules, selection: 2,
        reading: SettingsModel.Now(temperature: 84, rulePercent: 30),
        chartFixture: RuleChartState(
          rules: RulePresets.balanced.rules, selection: 2, drag: RuleChartState.Drag(kind: .edge, index: 2),
          pointer: hoverPoint(.edge(2), RulePresets.balanced.rules)))),
    SettingsFixture(
      file: "40-settings-rules-preview-countdown",
      model: SettingsModel(
        loginItem: .on, mode: .rules, rules: RulePresets.balanced.rules, selection: 1,
        reading: SettingsModel.Now(temperature: 84, rulePercent: 60), previewRemaining: 4, canPreview: true)),
    SettingsFixture(
      file: "41-settings-rules-quiet-custom",
      model: SettingsModel(
        loginItem: .on, mode: .rules, rules: [FanRule(above: 90, percent: 25), FanRule(above: 97, percent: 80)],
        reading: SettingsModel.Now(temperature: 62, rulePercent: nil))),
    SettingsFixture(
      file: "42-settings-rules-steady",
      model: SettingsModel(
        loginItem: .on, mode: .rules, rules: RulePresets.steady.rules,
        reading: SettingsModel.Now(temperature: 55, rulePercent: 15))),
    SettingsFixture(
      file: "43-settings-rules-save-failed",
      model: SettingsModel(
        loginItem: .on, saveFailed: true, mode: .rules, rules: RulePresets.cool.rules,
        reading: SettingsModel.Now(temperature: 96, rulePercent: 100))),
  ]

  /// A pointer position on a line of the chart, for the hover and drag screenshots.
  private static func hoverPoint(_ hit: RuleChartHit, _ rules: [FanRule]) -> CGPoint {
    let geometry = RuleChartGeometry(size: chartSize)
    switch hit {
    case .top(let index):
      let block = geometry.block(index, in: rules)
      return CGPoint(x: block.midX, y: block.minY)
    case .edge(let index):
      let block = geometry.block(index, in: rules)
      return CGPoint(x: block.minX, y: block.midY)
    default:
      return .zero
    }
  }

  struct PreciseFixture {
    let file: String
    let editor: RuleEditor
    let index: Int
    let temperature: String?
    let percent: String?
  }

  static let preciseFixtures: [PreciseFixture] = [
    PreciseFixture(file: "50-rule-precise", editor: RuleEditor(rules: RulePresets.balanced.rules), index: 1, temperature: nil, percent: nil),
    PreciseFixture(
      file: "51-rule-precise-out-of-range", editor: RuleEditor(rules: RulePresets.balanced.rules), index: 1,
      temperature: "99", percent: "20"),
  ]
}
