import Foundation
import Testing

@testable import FanCore

private let testFans = [
  FanState(index: 0, actualRPM: 1350, targetRPM: nil, minRPM: 1350, maxRPM: 5349, mode: .system, modeRaw: 3),
  FanState(index: 1, actualRPM: 1458, targetRPM: nil, minRPM: 1458, maxRPM: 5777, mode: .system, modeRaw: 3),
]

/// Runs `temperature(t)` through a fresh controller at 1 Hz and returns every output.
private func simulate(
  seconds: Int, bias: Double = 0, tuning: Tuning = Tuning(), _ temperature: (Int) -> Double?
) -> [ControlOutput] {
  let controller = Controller(tuning: tuning)
  let start = Date(timeIntervalSince1970: 0)
  return (0..<seconds).map { t in
    controller.step(ControlInput(
      time: start.addingTimeInterval(Double(t)), temperature: temperature(t), fans: testFans, bias: bias))
  }
}

private func levelChanges(_ outputs: [ControlOutput]) -> Int {
  zip(outputs, outputs.dropFirst()).filter { $0.level != $1.level }.count
}

/// Deterministic pseudo-noise in -1...1.
private func noise(_ t: Int) -> Double {
  sin(Double(t) * 12.9898) * 0.5 + sin(Double(t) * 4.1414) * 0.5
}

@Test func lightLoadIsLeftToMacOS() {
  let outputs = simulate(seconds: 600) { t in 78 + 8 * noise(t) }  // spiky, like idle on M3 Pro
  #expect(outputs.allSatisfy { $0.targets == nil })
}

@Test func sustainedLoadEngagesAndClimbsWithoutOscillating() {
  let outputs = simulate(seconds: 300) { t in t < 30 ? 78 : 100 + 4 * noise(t) }
  #expect(outputs.last?.level != nil)
  #expect(levelChanges(outputs) <= 6, "noise on a steady load must not cause level flapping")

  // Once engaged, levels only go up while the load is steady.
  let levels = outputs.compactMap(\.level)
  #expect(zip(levels, levels.dropFirst()).allSatisfy { $0 <= $1 })
}

@Test func releasesOnlyAfterSustainedCooling() {
  let tuning = Tuning()
  let outputs = simulate(seconds: 400, tuning: tuning) { t in t < 120 ? 100 : 70 }
  let firstRelease = outputs.indices.first { $0 > 120 && outputs[$0].targets == nil }
  #expect(firstRelease != nil)
  // Smoothing takes a few seconds, then the release dwell must fully elapse.
  #expect(firstRelease! >= 120 + Int(tuning.releaseDwell))
}

@Test func easesToMinimumBeforeHandingBack() {
  let outputs = simulate(seconds: 600) { t in t < 200 ? 105 : 60 }
  guard let release = outputs.indices.first(where: { $0 > 200 && outputs[$0].targets == nil }) else {
    Issue.record("never released")
    return
  }
  let lastHeld = outputs[release - 1].targets!
  #expect(zip(lastHeld, testFans).allSatisfy { $0.rpm <= $1.minRPM + 1 })
}

@Test func brieflyCoolingDoesNotRelease() {
  let outputs = simulate(seconds: 300) { t in (150..<170).contains(t) ? 70 : 100 }
  #expect(outputs[100...].allSatisfy { $0.targets != nil })
}

@Test func biasShiftsWhereHelpStarts() {
  let steady: (Int) -> Double = { _ in 90 }
  #expect(simulate(seconds: 60, bias: -1, steady).allSatisfy { $0.targets == nil })
  #expect(simulate(seconds: 60, bias: 1, steady).last?.targets != nil)
}

@Test func quietBiasCapsSpeedBelowBalanced() {
  let hot: (Int) -> Double = { _ in 115 }
  let quiet = simulate(seconds: 200, bias: -1, hot).last!.targets!
  let balanced = simulate(seconds: 200, bias: 0, hot).last!.targets!
  let cool = simulate(seconds: 200, bias: 1, hot).last!.targets!
  #expect(quiet[0].rpm < balanced[0].rpm)
  #expect(balanced[0].rpm < cool[0].rpm)
  #expect(cool[0].rpm == testFans[0].maxRPM)
}

@Test func speedChangesAreSlewLimited() {
  let tuning = Tuning()
  let outputs = simulate(seconds: 120, tuning: tuning) { t in t < 10 ? 70 : 120 }
  let rpms = outputs.compactMap { $0.targets?[0].rpm }
  for (a, b) in zip(rpms, rpms.dropFirst()) {
    #expect(b - a <= tuning.rampUp + 1)
    #expect(a - b <= tuning.rampDown + 1)
  }
}

@Test func lostSensorsHandBackToMacOS() {
  let outputs = simulate(seconds: 200) { t in t < 100 ? 105 : nil }
  #expect(outputs[105].targets != nil, "a short read failure keeps the last decision")
  #expect(outputs[115].targets == nil)
}

@Test func levelMappingCoversRange() {
  let controller = Controller()
  let tuning = controller.tuning
  #expect(controller.levelFor(tuning.engage - 0.1, engageAt: tuning.engage, fullAt: tuning.full) == 0)
  #expect(controller.levelFor(tuning.engage, engageAt: tuning.engage, fullAt: tuning.full) == 1)
  #expect(controller.levelFor(tuning.full + 20, engageAt: tuning.engage, fullAt: tuning.full) == tuning.levels)
}
