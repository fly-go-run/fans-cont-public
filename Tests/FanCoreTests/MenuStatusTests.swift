import Foundation
import Testing

@testable import FanCore

private let now = Date(timeIntervalSince1970: 1_800_000_000)

private func state(
  _ mode: AgentState.Mode, level: Int? = nil, temperature: Double? = 70, trend: Double? = 0, age: TimeInterval = 1
) -> AgentState {
  AgentState(
    updatedAt: now.addingTimeInterval(-age), mode: mode, reason: "english reason that must never be shown",
    temperature: temperature, trend: trend, level: level, targets: nil, bias: 0, pid: 1)
}

private func input(
  auto: Bool = true, bias: Double = 0, state: AgentState? = nil, running: Bool = true, approval: Bool = false,
  grace: Bool = false, canRestart: Bool = false, saveFailed: Bool = false, live: StatusInput.Live? = nil
) -> StatusInput {
  StatusInput(
    now: now, auto: auto, bias: bias, state: state, agentRunning: running, needsApproval: approval,
    suppressAgentNotice: grace, canRestartServices: canRestart, saveFailed: saveFailed, live: live)
}

private func live(
  temperature: Double? = 70, rpm: [Int] = [1350, 1450], helper: Bool = true, cooldown: Date? = nil,
  lease: Date? = nil, fullSpeed: Bool = false, conflicts: [String] = [], helpers: [String] = [], otherHolds: Bool = false,
  fansManual: Bool = false
) -> StatusInput.Live {
  StatusInput.Live(
    temperature: temperature, fanRPM: rpm, helperAvailable: helper, cooldownUntil: cooldown,
    manualLeaseUntil: lease, manualLeaseIsFullSpeed: fullSpeed, conflicts: conflicts, helpers: helpers, otherHoldsFans: otherHolds, fansManual: fansManual || otherHolds)
}

/// A state with the polish-round fields.
private func richState(
  _ mode: AgentState.Mode = .system, level: Int? = nil, temperature: Double? = 70, bias: Double = 0,
  effectiveBias: Double? = nil, onBattery: Bool? = nil, cooldown: Date? = nil, faults: [Int]? = nil
) -> AgentState {
  AgentState(
    updatedAt: now.addingTimeInterval(-1), mode: mode, reason: "", temperature: temperature, trend: 0, level: level,
    targets: nil, bias: bias, pid: 1, effectiveBias: effectiveBias, onBattery: onBattery, cooldownUntil: cooldown,
    fanFault: faults)
}

// MARK: bias

@Test func biasSnapsToQuarterStopsAndClamps() {
  #expect(BiasScale.snap(0.1) == 0)
  #expect(BiasScale.snap(0.13) == 0.25)
  #expect(BiasScale.snap(-0.4) == -0.5)
  #expect(BiasScale.snap(3) == 1)
  #expect(BiasScale.snap(-3) == -1)
  #expect(BiasScale.snap(.nan) == 0)
  #expect(BiasScale.snap(-0.01).sign == .plus, "no negative zero")
}

@Test func biasLabelsMatchTheCLIBands() {
  #expect(BiasScale.label(-1) == "最安静")
  #expect(BiasScale.label(-0.75) == "偏安静")
  #expect(BiasScale.label(-0.25) == "偏安静")
  #expect(BiasScale.label(0) == "均衡")
  #expect(BiasScale.label(0.5) == "偏凉快")
  #expect(BiasScale.label(1) == "最凉快")
}

@Test func biasStopsAreNineSteps() {
  let stops = stride(from: BiasScale.range.lowerBound, through: BiasScale.range.upperBound, by: BiasScale.step).map { $0 }
  #expect(stops.count == 9)
  #expect(stops.allSatisfy { BiasScale.snap($0) == $0 })
}

// MARK: headline, detail and controls, state by state

/// Headline, detail, notice, primary action, switch, slider.
private func shown(_ status: MenuStatus) -> String {
  [
    status.headline, status.detail ?? "-", status.notice?.text ?? "-", status.primaryAction?.title ?? "-",
    status.showsAutoSwitch ? "switch" : "no switch", status.showsBias ? "slider" : "no slider",
  ].joined(separator: " | ")
}

@Test func systemControlWithFansStopped() {
  let status = MenuStatus.make(input(state: state(.system, temperature: 52.4), live: live(temperature: 52.4, rpm: [0, 0])))
  #expect(status.icon == .system)
  #expect(shown(status) == "风扇由 macOS 控制 | 52°C · 风扇已停 | - | 全速运行 30 分钟 | switch | slider")
}

@Test func systemControlWithFansRunning() {
  let status = MenuStatus.make(input(state: state(.system, temperature: 61.4), live: live(temperature: 61.4, rpm: [1800, 1800])))
  #expect(shown(status) == "风扇由 macOS 控制 | 61°C · 1800 rpm | - | 全速运行 30 分钟 | switch | slider")
}

@Test func switchOffHidesTheSliderButKeepsFullSpeed() {
  let status = MenuStatus.make(input(auto: false, state: state(.off, temperature: nil), live: live(temperature: 64, rpm: [1350, 1458])))
  #expect(status.icon == .off)
  #expect(shown(status) == "风扇由 macOS 控制 | 64°C · 1458 rpm | - | 全速运行 30 分钟 | switch | no slider")
}

@Test func speedingUpDoesNotTalkAboutTrendOrTemperatureInTheHeadline() {
  let rising = MenuStatus.make(
    input(state: state(.holding, level: 2, temperature: 88, trend: 6), live: live(temperature: 88, rpm: [3157, 3409])))
  #expect(rising.icon == .auto)
  #expect(shown(rising) == "FansCont 正在提速 | 88°C · 3409 rpm | - | 全速运行 30 分钟 | switch | slider")
  for trend in [-3.0, 0.4, 6] {
    let status = MenuStatus.make(input(state: state(.holding, level: 3, temperature: 99, trend: trend)))
    #expect(status.headline == "FansCont 正在提速")
  }
  let noLevel = MenuStatus.make(input(state: state(.holding, level: nil)))
  #expect(noLevel.headline == "FansCont 正在提速")
}

@Test func topStepIsStillJustSpeedingUpAndEasingDown() {
  let top = MenuStatus.make(input(state: state(.holding, level: 6, temperature: 107), live: live(temperature: 107, rpm: [4700, 5090])))
  #expect(top.icon == .auto)
  #expect(shown(top) == "FansCont 正在提速 | 107°C · 5090 rpm | - | 全速运行 30 分钟 | switch | slider", "no second word for full speed")
  let easing = MenuStatus.make(input(state: state(.holding, level: 0, temperature: 81.6)))
  #expect(easing.icon == .auto)
  #expect(easing.headline == "FansCont 正在降速")
  #expect(easing.detail == "82°C")
  #expect(easing.showsBias)
}

@Test func headlinesDoNotMentionLevelsOrTheTemperature() {
  for level in 0...6 {
    let status = MenuStatus.make(input(state: state(.holding, level: level, temperature: 95)))
    #expect(!status.headline.contains("档"))
    #expect(!status.headline.contains("°"))
  }
}

@Test func headlineNeverShowsTheAgentsEnglishReason() {
  for mode in [AgentState.Mode.system, .holding, .override, .off, .error] {
    let status = MenuStatus.make(input(state: state(mode, level: 2), live: live()))
    #expect(!status.headline.contains("english"))
    #expect(!(status.detail ?? "").contains("english"))
  }
}

@Test func manualSettingShowsTimeLeftAndHidesTheSlider() {
  let status = MenuStatus.make(input(state: state(.override, temperature: 74), live: live(temperature: 74, lease: now.addingTimeInterval(12 * 60 - 20))))
  #expect(status.icon == .manual)
  #expect(shown(status) == "风扇已手动固定 | 还剩 12 分钟 · 74°C | - | 结束手动设置 | switch | no slider")
}

@Test func manualSettingWithoutAKnownEndOnlyShowsTheTemperature() {
  let status = MenuStatus.make(input(state: state(.override, temperature: 74)))
  #expect(status.icon == .manual)
  #expect(shown(status) == "风扇已手动固定 | 74°C | - | 结束手动设置 | switch | no slider")
}

@Test func fullSpeedRunning() {
  let status = MenuStatus.make(
    input(state: state(.override, temperature: 74), live: live(temperature: 74, lease: now.addingTimeInterval(28 * 60 - 20), fullSpeed: true)))
  #expect(status.icon == .manual)
  #expect(shown(status) == "全速运行中 | 还剩 28 分钟 · 74°C | - | 结束全速 | switch | no slider")
  #expect(status.iconLabel == "FansCont，风扇全速运行中")
}

@Test func liveLeaseBeatsStaleStateWhenOpen() {
  // The agent still says "override" for a moment after the lease ended.
  let status = MenuStatus.make(input(state: state(.override), live: live()))
  #expect(status.icon == .system)
  #expect(status.primaryAction == .fullSpeed)
}

@Test func manualLeaseWinsOverAutoOff() {
  let status = MenuStatus.make(input(auto: false, live: live(lease: now.addingTimeInterval(3 * 3600 + 120))))
  #expect(status.icon == .manual)
  #expect(status.detail?.hasPrefix("还剩 3 小时 2 分钟") == true)
}

@Test func turningTheSwitchBackOnBeforeTheAgentCatchesUpIsNotAProblem() {
  let status = MenuStatus.make(input(auto: true, state: state(.off, temperature: nil), live: live()))
  #expect(status.icon == .system)
  #expect(status.headline == "风扇由 macOS 控制")
}

@Test func approvalNeededIsTheHeadlineAndTheActionIsTheFirstRow() {
  let status = MenuStatus.make(input(state: nil, running: false, approval: true))
  #expect(status.icon == .attention)
  #expect(shown(status) == "需要允许在后台运行 | 允许前，风扇由 macOS 控制 | - | 打开登录项设置 | no switch | no slider")
  #expect(status.primaryAction == .openLoginItemsSettings)
  // Even with the switch off, and over a failed save.
  let off = MenuStatus.make(input(auto: false, approval: true, saveFailed: true))
  #expect(off.headline == "需要允许在后台运行")
  #expect(off.notice == nil)
}

@Test func servicesDownWithAndWithoutARestart() {
  let helperDown = MenuStatus.make(input(state: state(.error), canRestart: true, live: live(helper: false)))
  let agentDown = MenuStatus.make(input(state: nil, running: false, canRestart: true, live: live()))
  #expect(helperDown.icon == .attention)
  #expect(shown(helperDown) == "后台服务没有响应 | 风扇暂由 macOS 控制 · 70°C | - | 重新启动后台服务 | no switch | no slider")
  #expect(shown(helperDown) == shown(agentDown))

  let fromBuildFolder = MenuStatus.make(input(state: nil, running: false, canRestart: false, live: live()))
  #expect(shown(fromBuildFolder) == "后台服务没有响应 | 风扇暂由 macOS 控制 · 70°C | - | - | no switch | no slider")
  // Only said when the live read shows the fans with macOS.
  let heldByOther = MenuStatus.make(input(state: nil, running: false, live: live(conflicts: ["TG Pro"], otherHolds: true, fansManual: true)))
  #expect(heldByOther.detail == "风扇由 TG Pro 控制 · 70°C")
  let manualFans = MenuStatus.make(input(state: nil, running: false, live: live(fansManual: true)))
  #expect(manualFans.detail == "70°C", "no claim about who has them")
  let closed = MenuStatus.make(input(state: richState(.holding, level: 2, temperature: 88), running: false))
  #expect(closed.headline == "后台服务没有响应")
  #expect(closed.detail == nil, "no live read: nothing to base a claim on")
}

@Test func agentNotRunningIsFlaggedUnlessJustLoggedIn() {
  let stale = state(.holding, level: 3, age: 120)
  let flagged = MenuStatus.make(input(state: stale, running: false))
  #expect(flagged.icon == .attention)
  #expect(flagged.headline == "后台服务没有响应", "stale state must not claim the fans are being driven")

  let graceful = MenuStatus.make(input(state: stale, running: false, grace: true))
  #expect(graceful.icon == .system)
  #expect(graceful.headline == "风扇由 macOS 控制")
}

@Test func servicesDownIsIgnoredWhenTheSwitchIsOff() {
  let status = MenuStatus.make(input(auto: false, state: nil, running: false))
  #expect(status.icon == .off)
  #expect(status.headline == "风扇由 macOS 控制")
}

@Test func protectionCooldown() {
  let status = MenuStatus.make(
    input(state: state(.error, temperature: 96), live: live(temperature: 96, cooldown: now.addingTimeInterval(3 * 60 - 5))))
  #expect(status.icon == .attention)
  #expect(shown(status) == "过热保护中，风扇由 macOS 控制 | 约\u{00A0}3\u{00A0}分钟后恢复 · 96°C | - | - | switch | no slider")
  let soon = MenuStatus.make(input(state: state(.error, temperature: 108), live: live(temperature: 108, cooldown: now.addingTimeInterval(40))))
  #expect(soon.detail == "1 分钟内恢复 · 108°C")
  let over = MenuStatus.make(input(state: state(.system), live: live(cooldown: now.addingTimeInterval(-1))))
  #expect(over.headline == "风扇由 macOS 控制")
}

@Test func cooldownInStateAloneTurnsTheIconOver() {
  let status = MenuStatus.make(input(state: richState(.error, cooldown: now.addingTimeInterval(45))))
  #expect(status.icon == .attention)
  #expect(status.headline == "过热保护中，风扇由 macOS 控制")
  #expect(status.detail == "1 分钟内恢复 · 70°C")
}

@Test func theLaterOfLiveAndStateCooldownWins() {
  let status = MenuStatus.make(
    input(
      state: richState(.error, cooldown: now.addingTimeInterval(3 * 60)),
      live: live(cooldown: now.addingTimeInterval(60))))
  #expect(status.detail?.contains("3") == true)
}

@Test func anEndedOrStaleCooldownIsNotAProblem() {
  #expect(MenuStatus.make(input(state: richState(cooldown: now.addingTimeInterval(-5)))).headline == "风扇由 macOS 控制")
  // The agent isn't running: its state.json is history.
  let history = MenuStatus.make(input(state: richState(cooldown: now.addingTimeInterval(30)), running: false, grace: true))
  #expect(history.headline == "风扇由 macOS 控制")
}

@Test func aProgramThatIsMerelyRunning() {
  let status = MenuStatus.make(input(state: state(.system, temperature: 74), live: live(temperature: 74, conflicts: ["Macs Fan Control"])))
  #expect(status.icon == .system, "the user's own program isn't a fault")
  #expect(shown(status) == "FansCont 已暂停 | Macs Fan Control 退出后恢复 · 74°C | - | - | switch | no slider")
  let several = MenuStatus.make(input(state: state(.system, temperature: 74), live: live(temperature: 74, conflicts: ["TG Pro", "Stats"])))
  #expect(several.detail == "TG Pro 等退出后恢复 · 74°C")
}

@Test func aProgramHoldingTheFansIsNamedInTheHeadline() {
  let named = MenuStatus.make(
    input(state: state(.error, temperature: 74), live: live(temperature: 74, rpm: [2400, 2400], conflicts: ["Macs Fan Control"], otherHolds: true)))
  #expect(named.icon == .system)
  #expect(shown(named) == "风扇由 Macs Fan Control 控制 | FansCont 已暂停，它退出后恢复 · 74°C | - | - | switch | no slider")

  let unknown = MenuStatus.make(input(state: state(.system), live: live(temperature: 74, rpm: [2400, 2400], otherHolds: true)))
  #expect(unknown.headline == "风扇由其他程序控制")

  let several = MenuStatus.make(input(state: state(.system), live: live(conflicts: ["TG Pro", "Stats"], otherHolds: true)))
  #expect(several.headline == "风扇由其他程序控制", "can't tell which one")
}

@Test func aProgramHoldingTheFansOutranksTheSwitchBeingOff() {
  let status = MenuStatus.make(
    input(auto: false, state: state(.off, temperature: nil), live: live(temperature: 74, rpm: [2400, 2400], conflicts: ["TG Pro"], otherHolds: true)))
  #expect(status.icon == .off)
  #expect(shown(status) == "风扇由 TG Pro 控制 | 74°C · 2400 rpm | - | - | switch | no slider", "not paused: the switch is off")
  // With nobody holding them, the switch off still means macOS.
  #expect(MenuStatus.make(input(auto: false, live: live(conflicts: ["TG Pro"]))).headline == "风扇由 macOS 控制")
}

@Test func aLoneBackgroundComponentOnlyNamesWhoHoldsTheFans() {
  // Running but nobody has switched the fans: nothing to pause for.
  let idle = MenuStatus.make(input(state: state(.holding, level: 2), live: live(helpers: ["Macs Fan Control"])))
  #expect(idle.headline == "FansCont 正在提速")
  #expect(idle.showsBias)
  #expect(idle.primaryAction == .fullSpeed)
  // Fans in manual mode that aren't ours: the component's program is the likely holder.
  let held = MenuStatus.make(input(state: state(.system), live: live(helpers: ["Macs Fan Control"], otherHolds: true)))
  #expect(held.headline == "风扇由 Macs Fan Control 控制")
  // Just after our own hand-back the mode still reads manual: nothing to blame yet.
  let handBack = MenuStatus.make(input(state: state(.holding, level: 0), live: live(otherHolds: true)))
  #expect(handBack.headline == "FansCont 正在降速")
}

@Test func controlFailed() {
  let status = MenuStatus.make(input(state: state(.error, temperature: 74), live: live(temperature: 74, rpm: [0, 0])))
  #expect(status.icon == .attention)
  #expect(shown(status) == "FansCont 暂时无法控制风扇 | 风扇暂由 macOS 控制 · 74°C | - | - | switch | no slider")
  let held = MenuStatus.make(input(state: state(.error, temperature: 74), live: live(temperature: 74, fansManual: true)))
  #expect(held.detail == "74°C")
  #expect(MenuStatus.make(input(state: state(.error))).icon == .attention)
}

@Test func fanFaultStacksOnTheCurrentState() {
  let boosting = MenuStatus.make(
    input(state: richState(.holding, level: 3, temperature: 98, faults: [1]), live: live(temperature: 98, rpm: [3200, 0])))
  #expect(boosting.icon == .attention)
  #expect(boosting.notice == Notice(kind: .fanFault, text: "风扇 2 转速异常"))
  #expect(shown(boosting) == "FansCont 正在提速 | 98°C · 3200 rpm | 风扇 2 转速异常 | 全速运行 30 分钟 | switch | slider")
  #expect(boosting.iconLabel == "FansCont，需要注意：风扇 2 转速异常")

  let system = MenuStatus.make(input(state: richState(.system, faults: [0, 1]), live: live(rpm: [0, 0])))
  #expect(system.notice?.text == "风扇转速异常")
  #expect(system.headline == "风扇由 macOS 控制")

  let manual = MenuStatus.make(input(state: richState(.override, faults: [0]), live: live(lease: now.addingTimeInterval(600))))
  #expect(manual.notice?.kind == .fanFault)
  #expect(manual.primaryAction == .endManual)
}

@Test func fanFaultYieldsToStatesThatSpeakForThemselves() {
  let cooldown = MenuStatus.make(input(state: richState(.holding, cooldown: now.addingTimeInterval(30), faults: [0]), live: live()))
  #expect(cooldown.headline == "过热保护中，风扇由 macOS 控制")
  #expect(cooldown.notice == nil)
  let down = MenuStatus.make(input(state: richState(.holding, faults: [0]), live: live(helper: false)))
  #expect(down.headline == "后台服务没有响应")
  #expect(down.notice == nil)
  let other = MenuStatus.make(input(state: richState(.holding, level: 3, faults: [0]), live: live(conflicts: ["TG Pro"])))
  #expect(other.headline == "FansCont 已暂停")
  #expect(other.notice == nil)
  let failed = MenuStatus.make(input(state: richState(.error, faults: [0]), live: live()))
  #expect(failed.headline == "FansCont 暂时无法控制风扇")
  #expect(failed.notice?.kind == .fanFault, "the firmware backoff keeps the fault visible")
}

@Test func emptyFanFaultIsNoNotice() {
  #expect(MenuStatus.make(input(state: richState(faults: []), live: live())).notice == nil)
  #expect(MenuStatus.make(input(state: richState(faults: nil), live: live())).notice == nil)
}

@Test func saveFailureStacksOnANormalStateAndKeepsTheControls() {
  let status = MenuStatus.make(input(state: state(.system, temperature: 70), saveFailed: true, live: live(temperature: 70, rpm: [1350, 1458])))
  #expect(status.icon == .attention)
  #expect(shown(status) == "风扇由 macOS 控制 | 70°C · 1458 rpm | 设置没能保存，请再试一次 | 全速运行 30 分钟 | switch | slider")
  #expect(status.iconLabel == "FansCont，需要注意：设置没能保存，请再试一次")
}

@Test func saveFailureShowsWhereverTheSwitchIsShown() {
  for item in [
    input(state: state(.error), saveFailed: true, live: live()),
    input(state: state(.system), saveFailed: true, live: live(conflicts: ["TG Pro"])),
    input(state: state(.system), saveFailed: true, live: live(cooldown: now.addingTimeInterval(30))),
    input(auto: false, saveFailed: true, live: live()),
    input(state: state(.override), saveFailed: true, live: live(lease: now.addingTimeInterval(600))),
  ] {
    let status = MenuStatus.make(item)
    #expect(status.showsAutoSwitch)
    #expect(status.notice?.kind == .saveFailed)
    #expect(status.icon == .attention)
  }
  // It is feedback on what the user just did, so it also wins over a standing fan fault for those seconds.
  let fault = MenuStatus.make(input(state: richState(.holding, level: 2, faults: [0]), saveFailed: true, live: live()))
  #expect(fault.notice?.kind == .saveFailed)
}

@Test func saveFailureStaysOutWhereThereIsNoSwitch() {
  #expect(MenuStatus.make(input(approval: true, saveFailed: true)).notice == nil)
  #expect(MenuStatus.make(input(state: nil, running: false, saveFailed: true, live: live())).notice == nil)
}

@Test func nothingSaysTheUserHasToUseTheTerminalOrWhatWillHappenLater() {
  let inputs: [StatusInput] = [
    input(state: nil, running: false, live: live()),
    input(state: state(.error), live: live(helper: false)),
    input(approval: true),
    input(state: state(.error), live: live(conflicts: ["TG Pro"])),
    input(state: state(.error), live: live(conflicts: ["TG Pro"], otherHolds: true)),
    input(state: state(.error), live: live(cooldown: now.addingTimeInterval(90))),
    input(saveFailed: true),
  ]
  for item in inputs {
    let status = MenuStatus.make(item)
    let text = [status.headline, status.detail, status.notice?.text].compactMap { $0 }.joined()
    #expect(!text.contains("fan install"))
    #expect(!text.contains("终端"))
    #expect(!text.contains("自动恢复"))
    #expect(!text.contains("以后"))
  }
}

@Test func healthyStatesNeverShowANotice() {
  let cases: [StatusInput] = [
    input(state: state(.system), live: live()),
    input(state: state(.holding, level: 2), live: live()),
    input(state: state(.override), live: live(lease: now.addingTimeInterval(600))),
    input(state: state(.system), live: live(helpers: ["Macs Fan Control"])),
  ]
  for item in cases {
    #expect(MenuStatus.make(item).notice == nil)
  }
}

@Test func theSliderAndFullSpeedAppearOnlyWhileFansContCanMoveTheFans() {
  func controls(_ item: StatusInput) -> (slider: Bool, fullSpeed: Bool) {
    let status = MenuStatus.make(item)
    return (status.showsBias, status.primaryAction == .fullSpeed)
  }
  #expect(controls(input(state: state(.system), live: live())) == (true, true))
  #expect(controls(input(state: state(.holding, level: 3), live: live())) == (true, true))
  #expect(controls(input(state: state(.system))) == (true, true), "popup just opened: not known to be unavailable")
  #expect(controls(input(state: richState(faults: [1]), live: live())) == (true, true), "a fault isn't a reason to hide them")
  #expect(controls(input(state: state(.system), saveFailed: true, live: live())) == (true, true))
  // Switch off: full speed still works, the slider has nothing to steer.
  #expect(controls(input(auto: false, state: state(.off, temperature: nil), live: live())) == (false, true))
  #expect(controls(input(auto: false, state: nil, running: false, live: live(helper: false))) == (false, false))
  #expect(controls(input(state: nil, running: false, approval: true, live: live())) == (false, false))
  #expect(controls(input(state: nil, running: false, live: live())) == (false, false))
  #expect(controls(input(state: state(.error), live: live(helper: false))) == (false, false))
  #expect(controls(input(state: state(.system), live: live(cooldown: now.addingTimeInterval(30)))) == (false, false))
  #expect(controls(input(state: state(.system), live: live(conflicts: ["TG Pro"]))) == (false, false))
  #expect(controls(input(state: state(.system), live: live(otherHolds: true))) == (false, false))
  #expect(controls(input(state: state(.error), live: live())) == (false, false), "control failed")
  #expect(controls(input(state: state(.override), live: live(lease: now.addingTimeInterval(600)))) == (false, false))
}

@Test func theSwitchStaysExceptWhereItCouldDoNothing() {
  #expect(!MenuStatus.make(input(approval: true)).showsAutoSwitch)
  #expect(!MenuStatus.make(input(state: nil, running: false, live: live())).showsAutoSwitch)
  for item in [
    input(state: state(.override), live: live(lease: now.addingTimeInterval(600))),
    input(auto: false, live: live()),
    input(state: state(.system), live: live(conflicts: ["TG Pro"])),
    input(state: state(.error), live: live(cooldown: now.addingTimeInterval(30))),
    input(state: state(.error), live: live()),
  ] {
    #expect(MenuStatus.make(item).showsAutoSwitch)
  }
}

// MARK: icon labels

@Test func attentionIconLabelCarriesTheReason() {
  let status = MenuStatus.make(input(state: state(.error), live: live(cooldown: now.addingTimeInterval(120))))
  #expect(status.iconLabel == "FansCont，需要注意：过热保护中，风扇由 macOS 控制")
  #expect(MenuStatus.make(input(approval: true)).iconLabel == "FansCont，需要注意：需要允许在后台运行")
}

@Test func iconLabels() {
  #expect(MenuStatus.make(input(state: state(.system))).iconLabel == "FansCont，风扇由 macOS 控制")
  #expect(MenuStatus.make(input(state: state(.override))).iconLabel == "FansCont，风扇已手动固定")
  #expect(MenuStatus.make(input(state: state(.holding, level: 2))).iconLabel == "FansCont，正在调节风扇")
  #expect(MenuStatus.make(input(auto: false, state: nil)).iconLabel == "FansCont，风扇由 macOS 控制，高温时自动提速已关闭")
  // Another program around is the user's own doing: the plain icon, said out loud.
  #expect(MenuStatus.make(input(state: state(.system), live: live(conflicts: ["TG Pro"]))).iconLabel == "FansCont 已暂停")
  #expect(
    MenuStatus.make(input(state: state(.system), live: live(conflicts: ["TG Pro"], otherHolds: true))).iconLabel
      == "FansCont，风扇由 TG Pro 控制")
}

@Test func iconLabelsAreDistinct() {
  let labels = MenuIcon.allCases.map { MenuStatus(icon: $0, headline: "", detail: nil).iconLabel }
  #expect(Set(labels).count == MenuIcon.allCases.count)
}

@Test func theSwitchIsCalledByItsNewNameEverywhere() {
  let status = MenuStatus.make(input(state: state(.system), live: live()))
  #expect(status.biasHelp == "高温时自动提速，偏向更安静还是更凉快")
}

// MARK: formatting

@Test func durationText() {
  #expect(MenuStatus.durationText(10) == "不到 1 分钟")
  #expect(MenuStatus.durationText(60) == "1 分钟")
  #expect(MenuStatus.durationText(61) == "2 分钟")
  #expect(MenuStatus.durationText(8 * 60) == "8 分钟")
  #expect(MenuStatus.durationText(3599) == "1 小时")
  #expect(MenuStatus.durationText(3600) == "1 小时")
  #expect(MenuStatus.durationText(3600 + 5 * 60) == "1 小时 5 分钟")
}

@Test func fanTextHandlesStoppedAndSingleFans() {
  #expect(MenuStatus.fanText([0, 0]) == "风扇已停")
  #expect(MenuStatus.fanText([2300]) == "2300 rpm")
  #expect(MenuStatus.fanText([2300, 2410]) == "2410 rpm", "the fastest fan only")
  #expect(MenuStatus.fanText([3200, 0]) == "3200 rpm")
}

@Test func recoveryTextIsPhrasedWithoutAwkwardLessThanMinute() {
  #expect(MenuStatus.recoveryText(5) == "1 分钟内恢复")
  #expect(MenuStatus.recoveryText(60) == "1 分钟内恢复")
  #expect(MenuStatus.recoveryText(61) == "约\u{00A0}2\u{00A0}分钟后恢复")
  #expect(MenuStatus.recoveryText(3 * 60) == "约\u{00A0}3\u{00A0}分钟后恢复")
}

@Test func fanFaultNamesTheFanOnlyWhenThatHelps() {
  #expect(MenuStatus.fanFaultText([1], fanCount: 2) == "风扇 2 转速异常")
  #expect(MenuStatus.fanFaultText([0, 1], fanCount: 3) == "风扇 1、2 转速异常")
  #expect(MenuStatus.fanFaultText([0, 1], fanCount: 2) == "风扇转速异常", "all of them")
  #expect(MenuStatus.fanFaultText([0], fanCount: 1) == "风扇转速异常", "only one fan")
  #expect(MenuStatus.fanFaultText([1], fanCount: nil) == "风扇 2 转速异常")
  #expect(MenuStatus.fanFaultText([1, 1], fanCount: 3) == "风扇 2 转速异常")
}

@Test func conflictDisplayNames() {
  #expect(ConflictingProcess(pid: 1, path: "/Library/PrivilegedHelperTools/com.tunabellysoftware.TGFanHelper").displayName == "TG Pro")
  #expect(ConflictingProcess(pid: 1, path: "/Library/PrivilegedHelperTools/com.crystalidea.macsfancontrol.smcwrite").displayName == "Macs Fan Control")
  #expect(ConflictingProcess(pid: 1, path: "/Applications/Macs Fan Control.app/Contents/MacOS/Macs Fan Control").displayName == "Macs Fan Control")
  #expect(ConflictingProcess(pid: 1, path: "/Applications/Stats.app/Contents/MacOS/Stats").displayName == "Stats")
  #expect(ConflictingProcess(pid: 1, path: "/Library/PrivilegedHelperTools/some.fan.thing").displayName == "some.fan.thing")
}

// MARK: battery and menu bar temperature

@Test func quieterOnBatteryOnlySpeaksThroughTheSliderHelp() {
  let on = MenuStatus.make(input(bias: 0, state: richState(effectiveBias: -0.5, onBattery: true), live: live()))
  #expect(on.quieterOnBattery)
  #expect(on.biasHelp.hasSuffix("用电池时会更安静一些"))
  #expect(on.notice == nil)
  #expect(on.headline == "风扇由 macOS 控制", "nothing extra on screen")

  let plugged = MenuStatus.make(input(bias: 0, state: richState(effectiveBias: -0.5, onBattery: false), live: live()))
  #expect(!plugged.quieterOnBattery)
  let switchedOff = MenuStatus.make(input(bias: 0, state: richState(effectiveBias: 0, onBattery: true), live: live()))
  #expect(!switchedOff.quieterOnBattery)
  let old = MenuStatus.make(input(bias: 0, state: state(.system), live: live()))
  #expect(!old.quieterOnBattery)
}

@Test func menuBarTemperatureFollowsThePopupsNumber() {
  // The agent's smoothed value first, then the live read, then the app's own reading.
  let agent = MenuStatus.make(input(state: state(.holding, level: 2, temperature: 94.4), live: live(temperature: 99)))
  #expect(agent.menuBarTemperatureText == "94°")
  let liveOnly = MenuStatus.make(input(auto: false, state: state(.off, temperature: nil), live: live(temperature: 61.4)))
  #expect(liveOnly.menuBarTemperatureText == "61°")
  var own = input(auto: false, state: state(.off, temperature: nil))
  own.ownTemperature = 62.6
  #expect(MenuStatus.make(own).menuBarTemperatureText == "63°")
  #expect(MenuStatus.make(own).detail == nil, "the popup's detail line is untouched by it")
  #expect(MenuStatus.make(input(auto: false, state: nil, running: false)).menuBarTemperatureText == nil)
  // A dead agent's old number isn't shown.
  #expect(MenuStatus.make(input(state: state(.holding, level: 2, temperature: 94, age: 120), running: false, grace: true)).menuBarTemperatureText == nil)
}

// MARK: manual override (agent side)

@Test func overrideCountsOnlyForOtherClientsWithTimeLeft() {
  func lease(_ client: String, _ left: TimeInterval) -> Lease {
    Lease(client: client, targets: [], acquiredAt: now, expiresAt: now.addingTimeInterval(left))
  }
  #expect(!ManualOverride.isActive(lease: nil, now: now), "ended early: no lease at all")
  #expect(!ManualOverride.isActive(lease: lease(Identity.agentClient, 10), now: now), "our own lease isn't an override")
  #expect(!ManualOverride.isActive(lease: lease("cli", -1), now: now))
  #expect(ManualOverride.isActive(lease: lease("cli", 3000), now: now))
  #expect(ManualOverride.isActive(lease: lease("app", 60), now: now))
}

@Test func fullSpeedTargetsAreEveryFansMaximum() {
  let fans = [
    FanState(index: 0, actualRPM: 1350, targetRPM: nil, minRPM: 1350, maxRPM: 5349, mode: .system, modeRaw: 3),
    FanState(index: 1, actualRPM: 1458, targetRPM: nil, minRPM: 1458, maxRPM: 5777, mode: .system, modeRaw: 3),
  ]
  #expect(FullSpeed.targets(for: fans) == [FanTarget(fan: 0, rpm: 5349), FanTarget(fan: 1, rpm: 5777)])
  #expect(FullSpeed.duration == 1800)
  #expect(FullSpeed.client != Identity.agentClient, "must count as a manual override for the agent")
  let lease = Lease(client: FullSpeed.client, targets: [], acquiredAt: now, expiresAt: now.addingTimeInterval(60))
  #expect(FullSpeed.isFullSpeed(lease))
  #expect(ManualOverride.isActive(lease: lease, now: now))
}
