import CoreGraphics
import Foundation
import Testing

@testable import FanCore

private let fans = [
  FanState(index: 0, actualRPM: 1350, targetRPM: nil, minRPM: 1350, maxRPM: 5350, mode: .system, modeRaw: 3),
  FanState(index: 1, actualRPM: 1450, targetRPM: nil, minRPM: 1450, maxRPM: 5750, mode: .system, modeRaw: 3),
]

private func rules(_ pairs: (Int, Int)...) -> [FanRule] {
  pairs.map { FanRule(above: $0.0, percent: $0.1) }
}

// MARK: validation

@Test func validRulesPassUntouched() {
  let balanced = RulePresets.balanced.rules
  #expect(RuleSet.normalized(balanced) == balanced)
  #expect(RuleSet.problem(in: balanced) == nil)
}

@Test func normalizingSortsClampsAndDropsCloseSteps() {
  // Unsorted, a duplicate, one 2°C after its neighbour, one out of range.
  let messy = rules((90, 60), (80, 30), (80, 40), (82, 45), (120, 100), (30, 10))
  // 30→40 (10%), 80:30 (the first of the duplicates), 82 dropped (2°C), 90:60, 120→105:100.
  #expect(RuleSet.normalized(messy) == rules((40, 10), (80, 30), (90, 60), (105, 100)))
}

@Test func normalizingKeepsFiveAndRaisesFallingSpeeds() {
  let many = rules((40, 10), (50, 20), (60, 15), (70, 30), (80, 25), (90, 90), (100, 100))
  let fixed = RuleSet.normalized(many)!
  #expect(fixed.count == 5)
  #expect(fixed.map(\.percent) == [10, 20, 20, 30, 30], "a step never runs slower than the one before")
  #expect(RuleSet.normalized([]) == nil)
}

@Test func normalizingClampsPercent() {
  #expect(RuleSet.normalized(rules((80, 150), (90, -5)))?.map(\.percent) == [100, 100])
}

@Test func strictCheckNamesTheFirstProblem() {
  #expect(RuleSet.problem(in: []) == .empty)
  #expect(RuleSet.problem(in: rules((30, 10))) == .temperature(30))
  #expect(RuleSet.problem(in: rules((50, 101))) == .percent(101))
  #expect(RuleSet.problem(in: rules((50, 10), (52, 20))) == .tooClose(50, 52))
  #expect(RuleSet.problem(in: rules((50, 40), (60, 20))) == .decreasing(40, 20))
  #expect(RuleSet.problem(in: rules((40, 0), (50, 0), (60, 0), (70, 0), (80, 0), (90, 0))) == .tooMany)
}

// MARK: config

@Test func configWithoutRulesIsSmartAsBefore() throws {
  let old = Data(#"{"auto": true, "bias": 0.5}"#.utf8)
  let config = try IPCCoding.decoder().decode(AgentConfig.self, from: old)
  #expect(config.mode == .smart)
  #expect(config.rules == nil)
  #expect(config.activeRules == nil)
  #expect(config.bias == 0.5)
}

@Test func configRoundTripsRulesAndMode() throws {
  let config = AgentConfig(mode: .rules, rules: RulePresets.cool.rules)
  let data = try IPCCoding.encoder().encode(config)
  let back = try IPCCoding.decoder().decode(AgentConfig.self, from: data)
  #expect(back == config)
  #expect(back.activeRules == RulePresets.cool.rules)
}

@Test func rulesModeWithoutUsableRulesFallsBackToSmart() throws {
  for json in [#"{"mode":"rules"}"#, #"{"mode":"rules","rules":[]}"#, #"{"mode":"rules","rules":"nonsense"}"#, #"{"mode":"turbo"}"#] {
    let config = try IPCCoding.decoder().decode(AgentConfig.self, from: Data(json.utf8))
    #expect(config.mode == .smart, "\(json)")
    #expect(config.activeRules == nil)
  }
  // The other settings survive a broken rules entry.
  let kept = try IPCCoding.decoder().decode(AgentConfig.self, from: Data(#"{"bias":-0.5,"mode":"rules","rules":7}"#.utf8))
  #expect(kept.bias == -0.5)
}

@Test func loadedRulesAreRepairedAndNumbersMayBeDecimals() throws {
  let json = #"{"mode":"rules","rules":[{"above":90.0,"percent":60},{"above":80,"percent":70.4}]}"#
  let config = try IPCCoding.decoder().decode(AgentConfig.self, from: Data(json.utf8))
  #expect(config.rules == rules((80, 70), (90, 70)))
}

@Test func switchingToRulesFirstFillsInBalancedThenKeepsTheUsersSteps() {
  let first = AgentConfig().switching(to: .rules)
  #expect(first.mode == .rules)
  #expect(first.rules == RulePresets.balanced.rules)

  var edited = first
  edited.rules = rules((60, 20), (95, 90))
  let back = edited.switching(to: .smart)
  #expect(back.mode == .smart)
  #expect(back.rules == rules((60, 20), (95, 90)), "switching back to smart keeps the steps")
  #expect(back.switching(to: .rules).rules == rules((60, 20), (95, 90)))
}

@Test func settingRulesSwitchesToRulesAndRepairs() {
  let next = AgentConfig(bias: 0.25).settingRules(rules((90, 60), (80, 30)))
  #expect(next?.mode == .rules)
  #expect(next?.rules == rules((80, 30), (90, 60)))
  #expect(next?.bias == 0.25)
  #expect(AgentConfig().settingRules([]) == nil)
}

// MARK: presets, rpm, parsing

@Test func presetsAreTheAgreedOnes() {
  #expect(RulePresets.quiet.rules == rules((90, 25), (98, 100)))
  #expect(RulePresets.balanced.rules == rules((80, 30), (90, 60), (98, 100)))
  #expect(RulePresets.cool.rules == rules((70, 30), (82, 65), (92, 100)))
  #expect(RulePresets.steady.rules == rules((40, 15), (80, 50), (92, 100)))
  #expect(RulePresets.all.allSatisfy { RuleSet.problem(in: $0.rules) == nil })
  #expect(RulePresets.steady.rules[0].above == RuleSet.temperatureRange.lowerBound, "never stops")
}

@Test func presetNamesInBothLanguages() {
  #expect(RulePresets.named("安静") == RulePresets.quiet)
  #expect(RulePresets.named("Balanced") == RulePresets.balanced)
  #expect(RulePresets.named("cool") == RulePresets.cool)
  #expect(RulePresets.named("持续低速") == RulePresets.steady)
  #expect(RulePresets.named("steady") == RulePresets.steady)
  #expect(RulePresets.named("loud") == nil)
  #expect(RulePresets.matching(RulePresets.cool.rules) == RulePresets.cool)
  #expect(RulePresets.matching(rules((70, 30), (82, 65), (92, 99))) == nil)
  #expect(RuleChartText.presetTitle(for: RulePresets.quiet.rules) == "安静")
  #expect(RuleChartText.presetTitle(for: rules((70, 31))) == "自定义")
}

@Test func percentConvertsPerFan() {
  #expect(RuleSet.rpm(percent: 0, fan: fans[0]) == 1350, "0% is the minimum, not a stop")
  #expect(RuleSet.rpm(percent: 100, fan: fans[0]) == 5350)
  #expect(RuleSet.rpm(percent: 50, fan: fans[0]) == 3350)
  #expect(RuleSet.rpm(percent: 50, fan: fans[1]) == 3600, "each fan uses its own range")
  #expect(RuleSet.rpm(percent: 150, fan: fans[0]) == 5350)
}

@Test func cliSpecParsing() throws {
  #expect(try RuleSet.parse("80:30,90:60,98:100") == rules((80, 30), (90, 60), (98, 100)))
  #expect(try RuleSet.parse("90:60, 80:30") == rules((80, 30), (90, 60)), "sorted")
  #expect(try RuleSet.parse("80°C:30%,90:60%") == rules((80, 30), (90, 60)))
  #expect(throws: RuleSet.ParseError.self) { try RuleSet.parse("80-30") }
  #expect(throws: RuleSet.ParseError.self) { try RuleSet.parse("eighty:30") }
  #expect(throws: RuleSet.ParseError.self) { try RuleSet.parse("") }
  #expect(throws: RuleSet.ParseError.self) { try RuleSet.parse("80:30,81:40") }
  #expect(throws: RuleSet.ParseError.self) { try RuleSet.parse("80:60,90:30") }
  #expect(throws: RuleSet.ParseError.self) { try RuleSet.parse("20:30") }
  #expect(RuleSet.text(RulePresets.balanced.rules) == "80:30,90:60,98:100")
}

// MARK: controller

private let start = Date(timeIntervalSince1970: 0)

private func run(
  _ rules: [FanRule]?, seconds: Int, controller: Controller = Controller(), from second: Int = 0,
  _ temperature: (Int) -> Double?
) -> [ControlOutput] {
  (second..<second + seconds).map { t in
    controller.step(ControlInput(
      time: start.addingTimeInterval(Double(t)), temperature: temperature(t), fans: fans, bias: 0, rules: rules))
  }
}

@Test func belowTheFirstStepIsLeftToMacOS() {
  let outputs = run(RulePresets.balanced.rules, seconds: 300) { _ in 75 }
  #expect(outputs.allSatisfy { $0.targets == nil && $0.rule == nil })
  #expect(outputs[0].reason.contains("below 80°C"))
}

@Test func engagesAtTheStepAndReportsIt() {
  let outputs = run(RulePresets.balanced.rules, seconds: 60) { _ in 91 }
  let last = outputs.last!
  #expect(last.rule == FanRule(above: 90, percent: 60))
  #expect(last.level == 2)
  #expect(last.reason == "91°C ≥ 90°C — rule 2 of 3 (60%)")
  // Slew-limited climb towards 60% of the range.
  let goal = RuleSet.rpm(percent: 60, fan: fans[0])
  #expect(last.targets![0].rpm <= goal)
  let later = run(RulePresets.balanced.rules, seconds: 120) { _ in 91 }.last!
  #expect(later.targets![0].rpm == goal.rounded())
  #expect(later.targets![1].rpm == RuleSet.rpm(percent: 60, fan: fans[1]).rounded())
}

@Test func stepsUpImmediatelyWhenTheTemperatureReachesTheNextThreshold() {
  let controller = Controller()
  let r = RulePresets.balanced.rules
  let outputs = run(r, seconds: 120, controller: controller) { t in t < 60 ? 85 : 99 }
  #expect(outputs[50].rule?.above == 80)
  // Smoothing takes a few seconds; no dwell.
  let up = outputs.indices.first { $0 > 60 && outputs[$0].rule?.above == 98 }
  #expect(up != nil && up! < 75)
}

@Test func steppingDownWaitsForMarginAndDwellAndGoesOneAtATime() {
  let controller = Controller()
  let tuning = controller.tuning
  let r = RulePresets.balanced.rules
  var outputs = run(r, seconds: 200, controller: controller) { _ in 99 }
  #expect(outputs.last?.rule?.above == 98)
  // 96°C is below 98 but not by more than 3°C: stays, however long.
  outputs = run(r, seconds: 300, controller: controller, from: 200) { _ in 96 }
  #expect(outputs.allSatisfy { $0.rule?.above == 98 })
  // 94°C is clear of it: the step goes down after the dwell, and only one step.
  outputs = run(r, seconds: 200, controller: controller, from: 500) { _ in 94 }
  let firstDown = outputs.firstIndex { $0.rule?.above == 90 }
  #expect(firstDown != nil)
  #expect(firstDown! >= Int(tuning.downDwell) - 1, "not before the dwell")
  #expect(outputs.allSatisfy { $0.rule?.above != 80 }, "94°C is still above 90: it stops at the second step")
}

@Test func flickeringAroundAThresholdDoesNotFlapTheStep() {
  let r = RulePresets.balanced.rules
  let outputs = run(r, seconds: 900) { t in 90 + 2.5 * sin(Double(t) * 0.7) }
  let changes = zip(outputs, outputs.dropFirst()).filter { $0.rule != $1.rule }.count
  #expect(changes <= 2, "got \(changes) changes")
}

@Test func lowerFirstThenHandBackToMacOSAfterSustainedCooling() {
  let controller = Controller()
  let tuning = controller.tuning
  let r = RulePresets.balanced.rules
  _ = run(r, seconds: 200, controller: controller) { _ in 99 }
  // Below 77°C (80 − 3) for a long time.
  let outputs = run(r, seconds: 600, controller: controller, from: 200) { _ in 60 }
  let release = outputs.firstIndex { $0.targets == nil }
  #expect(release != nil)
  #expect(release! >= Int(tuning.releaseDwell))
  // Eased to the minimum before handing back.
  let lastHeld = outputs[release! - 1].targets!
  #expect(zip(lastHeld, fans).allSatisfy { $0.rpm <= $1.minRPM + 1 })
  #expect(outputs[release! - 1].level == 0)
}

@Test func justBelowTheFirstThresholdDoesNotRelease() {
  let controller = Controller()
  let r = RulePresets.balanced.rules
  _ = run(r, seconds: 100, controller: controller) { _ in 85 }
  let outputs = run(r, seconds: 600, controller: controller, from: 100) { _ in 78 }
  #expect(outputs.allSatisfy { $0.targets != nil }, "78°C is within 3°C of 80")
}

@Test func rulesIgnoreBiasAndCapsAreNotApplied() {
  let controller = Controller()
  let outputs = (0..<200).map { t in
    controller.step(ControlInput(
      time: start.addingTimeInterval(Double(t)), temperature: 99, fans: fans, bias: -1, rules: RulePresets.balanced.rules))
  }
  #expect(outputs.last!.targets![0].rpm == fans[0].maxRPM, "100% means the fan's maximum, whatever the bias")
}

@Test func rulesStillSlewLimitAndStillHandBackWhenSensorsDisappear() {
  let r = RulePresets.balanced.rules
  let tuning = Tuning()
  let outputs = run(r, seconds: 200) { t in t < 10 ? 70 : 105 }
  let rpms = outputs.compactMap { $0.targets?[0].rpm }
  for (a, b) in zip(rpms, rpms.dropFirst()) {
    #expect(b - a <= tuning.rampUp + 1)
    #expect(a - b <= tuning.rampDown + 1)
  }
  let lost = run(r, seconds: 100) { t in t < 50 ? 99 : nil }
  #expect(lost[55].targets != nil)
  #expect(lost[70].targets == nil)
}

@Test func switchingModeOrStepsWhileHoldingKeepsTheFansSteady() {
  let controller = Controller()
  _ = run(RulePresets.balanced.rules, seconds: 200, controller: controller) { _ in 95 }
  let before = controller.step(ControlInput(
    time: start.addingTimeInterval(200), temperature: 95, fans: fans, bias: 0, rules: RulePresets.balanced.rules)).targets![0].rpm
  // Steps replaced by a one-step set: re-mapped at once, still slew-limited from what was commanded.
  let after = controller.step(ControlInput(
    time: start.addingTimeInterval(201), temperature: 95, fans: fans, bias: 0, rules: rules((85, 20)))).targets![0].rpm
  #expect(abs(after - before) <= Tuning().rampDown + 1)
  // And back to smart.
  let smart = controller.step(ControlInput(time: start.addingTimeInterval(202), temperature: 95, fans: fans, bias: 0)).targets
  #expect(smart != nil)
  #expect(smart![0].rpm > 0)
}

@Test func smartModeIsUnchangedByHavingRulesAround() {
  let a = Controller()
  let b = Controller()
  for t in 0..<200 {
    let input = ControlInput(time: start.addingTimeInterval(Double(t)), temperature: 100, fans: fans, bias: 0)
    #expect(a.step(input).targets == b.step(input).targets)
  }
  #expect(a.step(ControlInput(time: start.addingTimeInterval(200), temperature: 100, fans: fans, bias: 0)).rule == nil)
}

// MARK: state, popup text

@Test func stateWithRuleEncodesTheStepAndOmitsItInSmartMode() throws {
  let state = AgentState(
    updatedAt: start, mode: .holding, reason: "r", temperature: 91, trend: 0, level: 2, targets: nil, bias: 0, pid: 1,
    adjust: .rules, rule: FanRule(above: 90, percent: 60))
  let json = String(decoding: try IPCCoding.encoder().encode(state), as: UTF8.self)
  #expect(json.contains(#""rule":{"above":90,"percent":60}"#))
  #expect(json.contains(#""adjust":"rules""#))
  let plain = AgentState(updatedAt: start, mode: .system, reason: "r", temperature: 70, trend: 0, level: nil, targets: nil, bias: 0, pid: 1)
  let plainJSON = String(decoding: try IPCCoding.encoder().encode(plain), as: UTF8.self)
  #expect(!plainJSON.contains("rule") && !plainJSON.contains("adjust"))
}

private let now = Date(timeIntervalSince1970: 1_800_000_000)

/// `#expect` can't call a mutating method directly.
private func run<T>(_ body: () -> T) -> T { body() }

private func holdingState(rule: FanRule?, level: Int? = 2) -> AgentState {
  AgentState(
    updatedAt: now.addingTimeInterval(-1), mode: .holding, reason: "", temperature: 91, trend: 0, level: level, targets: nil,
    bias: 0, pid: 1, adjust: rule == nil ? nil : .rules, rule: rule)
}

private func liveReading(_ rpm: [Int] = [3409, 3680]) -> StatusInput.Live {
  StatusInput.Live(temperature: 91, fanRPM: rpm, helperAvailable: true)
}

@Test func popupInRulesModeHidesTheSlider() {
  let state = holdingState(rule: FanRule(above: 90, percent: 60))
  let status = MenuStatus.make(StatusInput(now: now, auto: true, bias: 0, mode: .rules, state: state, agentRunning: true, live: liveReading()))
  #expect(status.headline == "FansCont 正在提速")
  #expect(status.detail == "91°C · 3680 rpm")
  #expect(!status.showsBias)
  #expect(status.usesRules)
  #expect(status.activeRule == FanRule(above: 90, percent: 60))
  #expect(status.allowsPreview)
}

@Test func popupInSmartModeIsAsBefore() {
  let state = holdingState(rule: nil)
  let status = MenuStatus.make(StatusInput(now: now, auto: true, bias: 0, state: state, agentRunning: true, live: liveReading()))
  #expect(status.detail == "91°C · 3680 rpm")
  #expect(status.showsBias)
  #expect(status.activeRule == nil)
}

@Test func otherStatesAddNothingInRulesMode() {
  let system = AgentState(updatedAt: now, mode: .system, reason: "", temperature: 73, trend: 0, level: nil, targets: nil, bias: 0, pid: 1)
  let macOS = MenuStatus.make(StatusInput(now: now, auto: true, bias: 0, mode: .rules, state: system, agentRunning: true, live: StatusInput.Live(temperature: 73, fanRPM: [0, 0])))
  #expect(macOS.headline == "风扇由 macOS 控制")
  #expect(macOS.detail == "73°C · 风扇已停")
  #expect(!macOS.showsBias)
  #expect(macOS.activeRule == nil)

  // Easing down: no step named.
  let easing = MenuStatus.make(StatusInput(
    now: now, auto: true, bias: 0, mode: .rules, state: holdingState(rule: nil, level: 0), agentRunning: true, live: liveReading([1890, 2010])))
  #expect(easing.headline == "FansCont 正在降速")
  #expect(easing.detail == "91°C · 2010 rpm")
}

@Test func previewIsOfferedOnlyWhereFullSpeedIs() {
  let manual = StatusInput.Live(temperature: 70, fanRPM: [3000], manualLeaseUntil: now.addingTimeInterval(600))
  let withLease = MenuStatus.make(StatusInput(now: now, auto: true, bias: 0, mode: .rules, state: nil, agentRunning: true, live: manual))
  #expect(!withLease.allowsPreview)
  let down = MenuStatus.make(StatusInput(now: now, auto: true, bias: 0, mode: .rules, state: nil, agentRunning: true, live: StatusInput.Live(temperature: 70, fanRPM: [0], helperAvailable: false)))
  #expect(!down.allowsPreview)
}

@Test func nowMarkerText() {
  #expect(RuleChartText.nowLabel(temperature: 72.6, rulePercent: 30) == "73°C · 风扇 30%")
  #expect(RuleChartText.nowLabel(temperature: 73, rulePercent: nil) == "73°C · 交给 macOS")
  #expect(RuleChartText.nowLabel(temperature: nil, rulePercent: 30) == nil)
  #expect(RuleChartText.previewTitle(remaining: nil) == "试听 5 秒")
  #expect(RuleChartText.previewTitle(remaining: 4) == "停止试听（4）")
  #expect(RuleChartText.segmentLabel(index: 1, rule: FanRule(above: 90, percent: 60)) == "第 2 档，90 度起，转速 60%")
}

// MARK: preview

@Test func previewTargetsAreThePercentOnEachFan() {
  #expect(RulePreview.targets(for: fans, percent: 100).map(\.rpm) == [5350, 5750])
  #expect(RulePreview.targets(for: fans, percent: 0).map(\.rpm) == [1350, 1450])
}

@Test func raisedNeverGoesBelowTheFloor() {
  let preview = [FanTarget(fan: 0, rpm: 2000), FanTarget(fan: 1, rpm: 3000)]
  let floor = [FanTarget(fan: 0, rpm: 4000), FanTarget(fan: 1, rpm: 1500)]
  #expect(RulePreview.raised(preview, toAtLeast: floor).map(\.rpm) == [4000, 3000])
  #expect(RulePreview.raised(preview, toAtLeast: []).map(\.rpm) == [2000, 3000])
}

@Test func leasePolicyPutsManualSettingsAheadOfAPreview() {
  #expect(LeasePolicy.mayTakeOver(client: RulePreview.client, from: nil))
  #expect(LeasePolicy.mayTakeOver(client: RulePreview.client, from: Identity.agentClient))
  #expect(LeasePolicy.mayTakeOver(client: RulePreview.client, from: RulePreview.client))
  #expect(!LeasePolicy.mayTakeOver(client: RulePreview.client, from: "cli"))
  #expect(!LeasePolicy.mayTakeOver(client: RulePreview.client, from: FullSpeed.client))
  #expect(LeasePolicy.mayTakeOver(client: "cli", from: RulePreview.client), "a manual setting may replace a preview")
  #expect(LeasePolicy.mayTakeOver(client: FullSpeed.client, from: "cli"))
}

@Test func theAgentRechecksAPreviewLeaseFast() {
  #expect(ManualOverride.recheckInterval(forClient: RulePreview.client) < ManualOverride.recheckInterval(forClient: "cli"))
  #expect(ManualOverride.recheckInterval(forClient: "cli") == ManualOverride.recheckInterval)
}

// MARK: editor

@Test func draggingABoundaryStopsAtTheLimitsWithoutMovingNeighbours() {
  var editor = RuleEditor(rules: RulePresets.balanced.rules)  // 80, 90, 98
  #expect(run { editor.setThreshold(1, to: 150) })
  #expect(editor.rules[1].above == 95, "3°C before 98")
  #expect(editor.rules[2].above == 98 && editor.rules[0].above == 80)
  #expect(run { editor.setThreshold(1, to: 0) })
  #expect(editor.rules[1].above == 83, "3°C after 80")
  #expect(!run { editor.setThreshold(1, to: 83) }, "no change reported")
  #expect(run { editor.setThreshold(0, to: 10) })
  #expect(editor.rules[0].above == 40)
  #expect(run { editor.setThreshold(2, to: 200) })
  #expect(editor.rules[2].above == 105)
}

@Test func draggingATopEdgeStopsBetweenTheNeighbours() {
  var editor = RuleEditor(rules: RulePresets.balanced.rules)  // 30, 60, 100
  editor.setPercent(1, to: 100)
  #expect(editor.rules[1].percent == 100)
  editor.setPercent(1, to: 0)
  #expect(editor.rules[1].percent == 30, "not below the step before")
  editor.setPercent(0, to: 90)
  #expect(editor.rules[0].percent == 30, "first step is capped by the second, which is 30 now")
  editor.setPercent(2, to: 5)
  #expect(editor.rules[2].percent == 30)
  #expect(editor.rules == rules((80, 30), (90, 30), (98, 30)))
  #expect(RuleSet.problem(in: editor.rules) == nil)
}

@Test func snapping() {
  #expect(RuleEditor.snapPercent(42.4, fine: false) == 40)
  #expect(RuleEditor.snapPercent(42.6, fine: false) == 45)
  #expect(RuleEditor.snapPercent(42.6, fine: true) == 43)
  #expect(RuleEditor.snapPercent(-20, fine: false) == 0)
  #expect(RuleEditor.snapPercent(180, fine: true) == 100)
  #expect(RuleEditor.snapTemperature(80.4) == 80)
  #expect(RuleEditor.snapTemperature(80.6) == 81)
  #expect(RuleEditor.snapTemperature(300) == 105)
}

@Test func insertingCutsAStepHalfwayBetweenTheNeighbours() {
  var editor = RuleEditor(rules: RulePresets.balanced.rules)  // 80:30, 90:60, 98:100
  // In the second step: between 60 and the next step's 100 → 80.
  #expect(editor.insertion(atTemperature: 94)?.rule == FanRule(above: 94, percent: 80))
  // In the first step: between 30 and 60 → 45.
  #expect(editor.insertion(atTemperature: 85)?.rule == FanRule(above: 85, percent: 45))
  // Before the first step: between 0 and 30 → 15.
  #expect(editor.insertion(atTemperature: 60)?.rule == FanRule(above: 60, percent: 15))
  // After the last: between 100 and 100.
  #expect(editor.insertion(atTemperature: 103)?.rule == FanRule(above: 103, percent: 100))
  // Too close to a step.
  #expect(editor.insertion(atTemperature: 82) == nil)
  #expect(editor.insertion(atTemperature: 88) == nil)
  #expect(editor.insertion(atTemperature: 80) == nil)
  #expect(run { editor.insert(atTemperature: 85) } == 1)
  #expect(editor.rules == rules((80, 30), (85, 45), (90, 60), (98, 100)))
  #expect(RuleSet.problem(in: editor.rules) == nil)
}

@Test func insertionRoundsToFiveAndStaysBetweenTheNeighbours() {
  let editor = RuleEditor(rules: rules((50, 31), (80, 32)))
  let rule = editor.insertion(atTemperature: 60)!.rule
  #expect((31...32).contains(rule.percent))
  #expect(RuleEditor(rules: rules((50, 20), (80, 35))).insertion(atTemperature: 60)?.rule.percent == 30, "27.5 rounds to 30")
}

@Test func nothingIsInsertedWhenFiveStepsExist() {
  var editor = RuleEditor(rules: rules((40, 10), (50, 20), (60, 30), (70, 40), (80, 50)))
  #expect(!editor.canAdd)
  #expect(editor.insertion(atTemperature: 95) == nil)
  #expect(run { editor.insert(atTemperature: 95) } == nil)
  #expect(editor.rules.count == 5)
}

@Test func removingKeepsAtLeastOneStep() {
  var editor = RuleEditor(rules: RulePresets.balanced.rules)
  #expect(run { editor.remove(1) } == 0)
  #expect(editor.rules == rules((80, 30), (98, 100)))
  #expect(run { editor.remove(0) } == 0)
  #expect(editor.rules == rules((98, 100)))
  #expect(!editor.canRemove)
  #expect(run { editor.remove(0) } == nil)
  #expect(editor.rules.count == 1)
}

@Test func typedInputExplainsWhatIsWrong() {
  var editor = RuleEditor(rules: RulePresets.balanced.rules)  // 80:30, 90:60, 98:100
  #expect(editor.check(index: 1, temperature: 90, percent: 60) == (nil, nil))
  let far = editor.check(index: 1, temperature: 130, percent: 150)
  #expect(far.temperature == .temperatureOutOfRange && far.percent == .percentOutOfRange)
  let close = editor.check(index: 1, temperature: 97, percent: 20)
  #expect(close.temperature == .temperatureNeighbours(83...95))
  #expect(close.percent == .percentNeighbours(30...100))
  #expect(editor.check(index: 1, temperature: nil, percent: nil) == (.notANumber, .notANumber))
  #expect(close.temperature!.message == "可填 83–95°C")
  #expect(close.percent!.message == "可填 30–100%")
  #expect(!run { editor.apply(index: 1, temperature: 97, percent: 60) }, "nothing is applied when either is refused")
  #expect(editor.rules == RulePresets.balanced.rules)
  #expect(run { editor.apply(index: 1, temperature: 92, percent: 70) })
  #expect(editor.rules[1] == FanRule(above: 92, percent: 70))
}

// MARK: chart geometry and interaction

private let geometry = RuleChartGeometry(size: CGSize(width: 360, height: 190))

@Test func geometryMapsBothWays() {
  let plot = geometry.plot
  #expect(geometry.x(temperature: 40) == plot.minX)
  #expect(geometry.x(temperature: 105) == plot.maxX)
  #expect(abs(geometry.temperature(x: geometry.x(temperature: 83)) - 83) < 1e-9)
  #expect(geometry.y(percent: 0) == plot.maxY)
  #expect(geometry.y(percent: 100) == plot.minY)
  #expect(abs(geometry.percent(y: geometry.y(percent: 35)) - 35) < 1e-9)
}

@Test func hitTestFindsEdgesBodiesAndBlank() {
  let r = RulePresets.balanced.rules  // 80:30, 90:60, 98:100
  let block1 = geometry.block(1, in: r)
  #expect(geometry.hit(at: CGPoint(x: block1.midX, y: block1.minY + 2), rules: r) == .top(1))
  #expect(geometry.hit(at: CGPoint(x: block1.midX, y: block1.minY - 5), rules: r) == .top(1))
  #expect(geometry.hit(at: CGPoint(x: block1.midX, y: block1.minY - 20), rules: r) == .blank)
  #expect(geometry.hit(at: CGPoint(x: block1.midX, y: block1.minY + 30), rules: r) == .body(1))
  #expect(geometry.hit(at: CGPoint(x: block1.minX - 4, y: block1.maxY - 10), rules: r) == .edge(1))
  #expect(geometry.hit(at: CGPoint(x: block1.minX + 4, y: block1.maxY - 10), rules: r) == .edge(1))
  // The grey area before the first step.
  #expect(geometry.hit(at: CGPoint(x: geometry.plot.minX + 30, y: geometry.plot.midY), rules: r) == .blank)
  // Outside the plot.
  #expect(geometry.hit(at: CGPoint(x: 2, y: 2), rules: r) == .blank)
}

@Test func theCornerBelongsToTheTopEdge() {
  let r = RulePresets.balanced.rules
  let block = geometry.block(1, in: r)
  for dx in [-5.0, -2, 0, 2, 5] {
    for dy in [-5.0, -2, 0, 2, 5] {
      #expect(geometry.hit(at: CGPoint(x: block.minX + dx, y: block.minY + dy), rules: r) == .top(1), "dx \(dx) dy \(dy)")
    }
  }
  // A step's riser is grabbable well below the corner.
  #expect(geometry.hit(at: CGPoint(x: block.minX, y: block.minY + 20), rules: r) == .edge(1))
}

@Test func targetsAreAtLeastTenPointsWide() {
  #expect(RuleChartGeometry.slop * 2 >= 10)
}

private func chart(_ rules: [FanRule] = RulePresets.balanced.rules, selection: Int? = nil) -> RuleChartState {
  RuleChartState(rules: rules, selection: selection)
}

@Test func clickingSelectsAndClickingBlankDeselects() {
  var state = chart()
  let block = geometry.block(1, in: state.rules)
  #expect(run { state.mouseDown(at: CGPoint(x: block.midX, y: block.midY + 10), clickCount: 1, geometry: geometry) } == .none)
  #expect(state.selection == 1)
  #expect(run { state.mouseUp(geometry: geometry) } == .none)
  _ = state.mouseDown(at: CGPoint(x: block.midX, y: geometry.plot.minY + 5), clickCount: 1, geometry: geometry)
  #expect(state.selection == nil)
}

@Test func draggingATopEdgeChangesSpeedInFiveStepsAndCommitsOnRelease() {
  var state = chart()
  let block = geometry.block(1, in: state.rules)
  let grab = CGPoint(x: block.midX, y: block.minY + 1)
  #expect(run { state.mouseDown(at: grab, clickCount: 1, geometry: geometry) } == .none)
  #expect(state.cursor == .upDown)
  state.mouseDragged(to: CGPoint(x: grab.x, y: geometry.y(percent: 78) + 1), fine: false, geometry: geometry)
  #expect(state.rules[1].percent == 80)
  #expect(state.readout == "80%")
  state.mouseDragged(to: CGPoint(x: grab.x, y: geometry.y(percent: 78) + 1), fine: true, geometry: geometry)
  #expect(state.rules[1].percent == 78)
  #expect(run { state.mouseUp(geometry: geometry) } == .commit)
  #expect(state.drag == nil)
  #expect(state.selection == 1)
}

@Test func draggingPastALimitStopsThere() {
  var state = chart()
  let block = geometry.block(1, in: state.rules)
  let grab = CGPoint(x: block.midX, y: block.minY)
  _ = state.mouseDown(at: grab, clickCount: 1, geometry: geometry)
  state.mouseDragged(to: CGPoint(x: grab.x, y: geometry.plot.maxY + 40), fine: false, geometry: geometry)
  #expect(state.rules[1].percent == 30, "not below the first step")
  state.mouseDragged(to: CGPoint(x: grab.x, y: -50), fine: false, geometry: geometry)
  #expect(state.rules[1].percent == 100)
  #expect(state.rules[0].percent == 30 && state.rules[2].percent == 100, "neighbours untouched")
}

@Test func draggingABoundaryMovesTheThresholdWithoutJumping() {
  var state = chart()
  let block = geometry.block(1, in: state.rules)
  // Grab 3 pt to the left of the line: the line should not snap to the pointer.
  let grab = CGPoint(x: block.minX - 3, y: block.maxY - 15)
  _ = state.mouseDown(at: grab, clickCount: 1, geometry: geometry)
  #expect(state.cursor == .leftRight)
  state.mouseDragged(to: grab, fine: false, geometry: geometry)
  #expect(state.rules[1].above == 90, "no movement, no change")
  let per = geometry.x(temperature: 1) - geometry.x(temperature: 0)
  state.mouseDragged(to: CGPoint(x: grab.x + per * 3, y: grab.y), fine: false, geometry: geometry)
  #expect(state.rules[1].above == 93)
  #expect(state.readout == "93°C")
  state.mouseDragged(to: CGPoint(x: grab.x + 400, y: grab.y), fine: false, geometry: geometry)
  #expect(state.rules[1].above == 95, "stops 3°C before the next step")
  state.mouseDragged(to: CGPoint(x: grab.x - 400, y: grab.y), fine: false, geometry: geometry)
  #expect(state.rules[1].above == 83)
  #expect(state.rules[0].above == 80 && state.rules[2].above == 98)
}

@Test func aClickWithoutMovingDoesNotCommit() {
  var state = chart()
  let block = geometry.block(1, in: state.rules)
  _ = state.mouseDown(at: CGPoint(x: block.midX, y: block.minY), clickCount: 1, geometry: geometry)
  #expect(run { state.mouseUp(geometry: geometry) } == .none)
}

@Test func hoverShowsTheCursorAndTheHighlightedLine() {
  var state = chart()
  let block = geometry.block(1, in: state.rules)
  state.mouseMoved(to: CGPoint(x: block.midX, y: block.minY + 1), geometry: geometry)
  #expect(state.cursor == .upDown && state.highlighted == .top(1))
  state.mouseMoved(to: CGPoint(x: block.minX, y: block.maxY - 20), geometry: geometry)
  #expect(state.cursor == .leftRight && state.highlighted == .edge(1))
  state.mouseMoved(to: CGPoint(x: block.midX, y: block.midY + 20), geometry: geometry)
  #expect(state.cursor == .arrow && state.highlighted == nil)
  state.mouseExited()
  #expect(state.hover == nil)
}

@Test func doubleClickOnBlankAddsAStepAndSelectsIt() {
  var state = chart()
  let point = CGPoint(x: geometry.x(temperature: 85), y: geometry.plot.minY + 5)
  _ = state.mouseDown(at: point, clickCount: 1, geometry: geometry)
  #expect(state.rules.count == 3)
  #expect(run { state.mouseDown(at: point, clickCount: 2, geometry: geometry) } == .commit)
  #expect(state.rules == rules((80, 30), (85, 45), (90, 60), (98, 100)))
  #expect(state.selection == 1)
}

@Test func doubleClickDoesNothingAtFiveStepsOrTooCloseToAStep() {
  var full = chart(rules((40, 10), (50, 20), (60, 30), (70, 40), (80, 50)))
  let point = CGPoint(x: geometry.x(temperature: 95), y: geometry.plot.minY + 5)
  #expect(run { full.mouseDown(at: point, clickCount: 2, geometry: geometry) } == .none)
  #expect(full.rules.count == 5)

  var state = chart()
  let close = CGPoint(x: geometry.x(temperature: 92), y: geometry.plot.minY + 5)
  #expect(run { state.mouseDown(at: close, clickCount: 2, geometry: geometry) } == .none)
  #expect(state.rules.count == 3)
}

@Test func doubleClickOnABlockOpensTheTypedInput() {
  var state = chart()
  let block = geometry.block(2, in: state.rules)
  #expect(run { state.mouseDown(at: CGPoint(x: block.midX, y: block.midY), clickCount: 2, geometry: geometry) } == .precise(2))
  #expect(state.selection == 2)
}

@Test func contextMenuTargets() {
  let state = chart()
  let block = geometry.block(1, in: state.rules)
  // Above a block (empty chart) still means that block's column.
  #expect(state.contextSegment(at: CGPoint(x: block.midX, y: geometry.plot.minY + 3), geometry: geometry) == 1)
  #expect(state.contextSegment(at: CGPoint(x: block.midX, y: block.midY + 10), geometry: geometry) == 1)
  #expect(state.contextSegment(at: CGPoint(x: geometry.plot.minX + 10, y: geometry.plot.midY), geometry: geometry) == nil)
  #expect(state.insertionTemperature(at: CGPoint(x: geometry.x(temperature: 94), y: 60), geometry: geometry) == 94)
  #expect(state.insertionTemperature(at: CGPoint(x: geometry.x(temperature: 91), y: 60), geometry: geometry) == nil)
}

@Test func keyboardAdjustsTheSelectedStep() {
  var state = chart(selection: 1)  // 90:60
  #expect(run { state.key(.up) } == .commit)
  #expect(state.rules[1].percent == 65)
  #expect(run { state.key(.down, option: true) } == .commit)
  #expect(state.rules[1].percent == 64)
  #expect(run { state.key(.right) } == .commit)
  #expect(state.rules[1].above == 91)
  #expect(run { state.key(.left, shift: true) } == .commit)
  #expect(state.rules[1].above == 86)
  #expect(run { state.key(.up) } == .commit)
  // At a limit: handled, nothing to write.
  var capped = chart(selection: 2)
  #expect(run { capped.key(.up) } == .handled)
  #expect(capped.rules == RulePresets.balanced.rules)
}

@Test func keyboardWithoutSelectionDoesNothingExceptTab() {
  var state = chart()
  #expect(run { state.key(.up) } == .ignored)
  #expect(run { state.key(.delete) } == .ignored)
  #expect(run { state.key(.tab) } == .handled)
  #expect(state.selection == 0)
}

@Test func tabWalksTheStepsAndLeavesAtTheEnds() {
  var state = chart(selection: 0)
  #expect(run { state.key(.tab) } == .handled && state.selection == 1)
  #expect(run { state.key(.tab) } == .handled && state.selection == 2)
  #expect(run { state.key(.tab) } == .ignored, "last step: focus moves on")
  #expect(run { state.key(.backtab) } == .handled && state.selection == 1)
  #expect(run { state.key(.backtab) } == .handled && state.selection == 0)
  #expect(run { state.key(.backtab) } == .ignored)
  var none = chart()
  #expect(run { none.key(.backtab) } == .handled && none.selection == 2)
}

@Test func deleteRemovesTheSelectedStepButNotTheLast() {
  var state = chart(selection: 1)
  #expect(run { state.key(.delete) } == .commit)
  #expect(state.rules == rules((80, 30), (98, 100)))
  #expect(state.selection == 0)
  #expect(run { state.key(.delete) } == .commit)
  #expect(state.rules.count == 1)
  #expect(run { state.key(.delete) } == .handled)
  #expect(state.rules.count == 1)
  #expect(run { state.remove(0) } == .none)
}

@Test func accessibilityAdjustmentsUseTheSameEditor() {
  var state = chart()
  #expect(run { state.adjust(1, percent: 5) } == .commit)
  #expect(state.rules[1].percent == 65)
  #expect(run { state.adjust(1, temperature: -1) } == .commit)
  #expect(state.rules[1].above == 89)
  #expect(run { state.adjust(2, percent: 5) } == .none, "already 100%")
  #expect(state.selection == 2)
}

@Test func newRulesFromOutsideDropADragAndAStaleSelection() {
  var state = chart(selection: 2)
  state.drag = RuleChartState.Drag(kind: .top, index: 2)
  state.setRules(rules((80, 30)))
  #expect(state.drag == nil)
  #expect(state.selection == nil)
}

// MARK: helper: preview and ownership

private func helperApply(_ core: HelperCore, client: String, _ rpm: [Double], ttl: Double = 60) -> HelperResponse {
  core.handle(HelperRequest(
    op: .apply, targets: rpm.enumerated().map { FanTarget(fan: $0.offset, rpm: $0.element) }, ttlSeconds: ttl, client: client))
}

@Test func helperRefusesAPreviewOverAManualOrFullSpeedLease() {
  for holder in ["cli", FullSpeed.client] {
    let h = Harness()
    let core = h.makeCore()
    #expect(helperApply(core, client: holder, [5349, 5777]).ok)
    let refused = helperApply(core, client: RulePreview.client, [2550, 2550], ttl: 5)
    #expect(!refused.ok, "\(holder)")
    #expect(refused.error?.contains(holder) == true)
    #expect(core.lease?.client == holder)
    #expect(core.lease?.targets.map(\.rpm) == [5349, 5777], "the setting is untouched")
  }
}

@Test func helperRefusesAPreviewOverAManualLeaseThatIsStillThereButAcceptsOnceItEnded() {
  let h = Harness()
  let core = h.makeCore()
  _ = helperApply(core, client: "cli", [3000, 3000], ttl: 30)
  h.clock.advance(31)  // expired, the helper's tick hasn't run yet
  #expect(helperApply(core, client: RulePreview.client, [2000, 2000], ttl: 5).ok)
  #expect(core.lease?.client == RulePreview.client)
}

@Test func helperAcceptsAPreviewWithNoLeaseAndRenewalsOfItself() {
  let h = Harness()
  let core = h.makeCore()
  #expect(helperApply(core, client: RulePreview.client, [2000, 2100], ttl: 5).ok)
  #expect(helperApply(core, client: RulePreview.client, [2000, 2100], ttl: 5).ok)
  // And a manual setting may take over from it.
  #expect(helperApply(core, client: "cli", [4000, 4000]).ok)
  #expect(core.lease?.client == "cli")
}

@Test func previewOverTheAgentNeverGoesBelowTheAgentsCurrentLease() {
  let h = Harness()
  let core = h.makeCore()
  #expect(helperApply(core, client: Identity.agentClient, [3150, 3300]).ok)
  let response = helperApply(core, client: RulePreview.client, [2670, 4000], ttl: 5)
  #expect(response.ok)
  #expect(response.lease?.client == RulePreview.client)
  #expect(response.lease?.targets.map(\.rpm) == [3150, 4000], "per fan, the larger")
  #expect(h.hardware.fans[0].targetRPM == 3150)
}

@Test func cancellingAPreviewReleasesOnlyAPreview() {
  let h = Harness()
  let core = h.makeCore()
  _ = helperApply(core, client: RulePreview.client, [2000, 2000], ttl: 5)
  #expect(core.handle(HelperRequest(op: .release, client: RulePreview.client, onlyIfOwner: true)).lease == nil)
  #expect(!core.isHoldingFans)

  // A manual setting took over between the preview and its cancel: the cancel changes nothing.
  _ = helperApply(core, client: "cli", [3000, 3000])
  let cancel = core.handle(HelperRequest(op: .release, client: RulePreview.client, onlyIfOwner: true))
  #expect(cancel.lease?.client == "cli")
  #expect(core.isHoldingFans)
  // Even without asking for it: a preview client's release is always its own only.
  _ = core.handle(HelperRequest(op: .release, client: RulePreview.client))
  #expect(core.lease?.client == "cli")
  // Ordinary release is as before.
  _ = core.handle(HelperRequest(op: .release, client: "cli"))
  #expect(!core.isHoldingFans)
}

@Test func onlyIfOwnerReleasesOwnLeasesAndNoLeaseIsNotCleanedUp() {
  let h = Harness()
  let core = h.makeCore()
  _ = helperApply(core, client: "cli", [3000, 3000])
  #expect(core.handle(HelperRequest(op: .release, client: "app", onlyIfOwner: true)).lease?.client == "cli")
  #expect(core.handle(HelperRequest(op: .release, client: "cli", onlyIfOwner: true)).lease == nil)
  let releases = h.hardware.releaseCount
  _ = core.handle(HelperRequest(op: .release, client: "app", onlyIfOwner: true))
  #expect(h.hardware.releaseCount == releases, "nothing held: nothing to do")
}

@Test func oldRequestsWithoutTheNewFieldStillDecode() throws {
  let json = Data(#"{"op":"release","client":"cli"}"#.utf8)
  let request = try IPCCoding.decoder().decode(HelperRequest.self, from: json)
  #expect(request.onlyIfOwner == nil)
  #expect(!LeasePolicy.releasesOnlyOwn(request))
}

// MARK: oversized numbers, state, test directory

@Test func absurdRuleNumbersNeverCrashTheLoader() throws {
  let cases = [
    #"{"mode":"rules","rules":[{"above":1e20,"percent":50}]}"#,
    #"{"mode":"rules","rules":[{"above":-1e20,"percent":1e300}]}"#,
    #"{"mode":"rules","rules":[{"above":"NaN","percent":5}]}"#,
    #"{"mode":"rules","rules":[{"above":9223372036854775807,"percent":-9223372036854775808}]}"#,
    #"{"mode":"rules","rules":[{"above":1e400,"percent":5}]}"#,
  ]
  for json in cases {
    let config = try IPCCoding.decoder().decode(AgentConfig.self, from: Data(json.utf8))
    if let rules = config.rules { #expect(RuleSet.problem(in: rules) == nil, "\(json)") }
  }
  let huge = try IPCCoding.decoder().decode(AgentConfig.self, from: Data(cases[0].utf8))
  #expect(huge.rules == [FanRule(above: 105, percent: 50)])
  let negative = try IPCCoding.decoder().decode(AgentConfig.self, from: Data(cases[1].utf8))
  #expect(negative.rules == [FanRule(above: 40, percent: 100)])
  #expect(try IPCCoding.decoder().decode(AgentConfig.self, from: Data(cases[2].utf8)).mode == .smart)
}

@Test func aPreviewHeldOffByTheAgentIsNotShownAsManual() {
  let state = AgentState(
    updatedAt: now.addingTimeInterval(-1), mode: .override, reason: "", temperature: 80, trend: 0, level: nil, targets: nil,
    bias: 0, pid: 1, overrideClient: RulePreview.client)
  let preview = MenuStatus.make(StatusInput(now: now, auto: true, bias: 0, mode: .rules, state: state, agentRunning: true))
  #expect(preview.primaryAction != .endManual)
  #expect(preview.icon != .manual)
  let cli = AgentState(
    updatedAt: now.addingTimeInterval(-1), mode: .override, reason: "", temperature: 80, trend: 0, level: nil, targets: nil,
    bias: 0, pid: 1, overrideClient: "cli")
  let manual = MenuStatus.make(StatusInput(now: now, auto: true, bias: 0, state: cli, agentRunning: true))
  #expect(manual.primaryAction == .endManual)
}

@Test func supportDirectoryCanBeRedirectedForTests() {
  // The variable is read per call; the process environment isn't ours to change in a parallel test run, so this
  // only checks the default and the name.
  #expect(AgentFiles.supportDirectoryVariable == "FANSCONT_SUPPORT_DIR")
  if ProcessInfo.processInfo.environment["FANSCONT_SUPPORT_DIR"] == nil {
    #expect(AgentFiles.directory.path.hasSuffix("Library/Application Support/FansCont"))
  } else {
    #expect(AgentFiles.directory.path == ProcessInfo.processInfo.environment["FANSCONT_SUPPORT_DIR"])
  }
}

@Test func leaseTTLCountsFromTheMomentTheFansAreTaken() {
  let h = Harness()
  let core = h.makeCore()
  let clock = h.clock
  h.hardware.onTakeManual = { clock.advance(6) }  // a slow Ftst unlock
  let started = clock.now
  let response = helperApply(core, client: RulePreview.client, [2000, 2000], ttl: 5)
  #expect(response.ok)
  #expect(response.lease?.expiresAt == started.addingTimeInterval(6 + 5))
  // The next tick must not find it already over.
  h.hardware.onTakeManual = nil
  clock.advance(1)
  core.tick()
  #expect(core.isHoldingFans)
  clock.advance(5)
  core.tick()
  #expect(!core.isHoldingFans)
}
