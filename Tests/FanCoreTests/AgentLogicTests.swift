import Foundation
import Testing

@testable import FanCore

private let t0 = Date(timeIntervalSince1970: 2_000_000)

private func fan(_ index: Int, rpm: Double, mode: FanMode? = .manual, min: Double = 1350) -> FanState {
  FanState(index: index, actualRPM: rpm, targetRPM: nil, minRPM: min, maxRPM: 5349, mode: mode, modeRaw: mode == .manual ? 1 : 3)
}

private let asked = [FanTarget(fan: 0, rpm: 1500), FanTarget(fan: 1, rpm: 1600)]

// MARK: fan faults

@Test func spinUpWithinTheGraceTimeIsNotAFault() {
  var detector = FanFaultDetector()
  // 0 rpm at first, then the fan climbs: nothing to report at any point.
  let readings: [Double] = [0, 0, 0, 40, 400, 900, 1300]
  for (second, rpm) in readings.enumerated() {
    let result = detector.observe(now: t0.addingTimeInterval(Double(second)), targets: asked, fans: [fan(0, rpm: rpm), fan(1, rpm: 1600)])
    #expect(result.faulty.isEmpty)
    #expect(result.retake.isEmpty)
  }
  // A fan that never got going is only reported once the grace time has passed since it was asked to spin.
  var slow = FanFaultDetector()
  let step1 = slow.observe(now: t0, targets: asked, fans: [fan(0, rpm: 0), fan(1, rpm: 1600)])
  #expect(step1.faulty.isEmpty)
  let step2 = slow.observe(now: t0.addingTimeInterval(9.5), targets: asked, fans: [fan(0, rpm: 0), fan(1, rpm: 1600)])
  #expect(step2.faulty.isEmpty)
}

@Test func fanThatStaysStoppedInManualModeIsReportedThenClearedWhenItSpins() {
  var detector = FanFaultDetector()
  let stopped = [fan(0, rpm: 0), fan(1, rpm: 1600)]
  _ = detector.observe(now: t0, targets: asked, fans: stopped)
  let fault = detector.observe(now: t0.addingTimeInterval(10), targets: asked, fans: stopped)
  #expect(fault.faulty == [0])
  #expect(fault.appeared == [0])
  #expect(fault.retake.isEmpty, "mode is manual, so it isn't firmware taking the fan back")

  let again = detector.observe(now: t0.addingTimeInterval(11), targets: asked, fans: stopped)
  #expect(again.faulty == [0])
  #expect(again.appeared.isEmpty, "reported once")

  let recovered = detector.observe(now: t0.addingTimeInterval(12), targets: asked, fans: [fan(0, rpm: 1400), fan(1, rpm: 1600)])
  #expect(recovered.faulty.isEmpty)
  #expect(recovered.cleared == [0])
  #expect(detector.faultyFans.isEmpty)
}

@Test func firmwareTakingTheFanBackIsRetakenOnceBeforeItCountsAsAFault() {
  var detector = FanFaultDetector()
  let parked = [fan(0, rpm: 0, mode: .system), fan(1, rpm: 1600)]
  _ = detector.observe(now: t0, targets: asked, fans: parked)

  let first = detector.observe(now: t0.addingTimeInterval(10), targets: asked, fans: parked)
  #expect(first.retake == [0])
  #expect(first.faulty.isEmpty)

  // The clock restarts after the retake, and the retake isn't repeated.
  let during = detector.observe(now: t0.addingTimeInterval(15), targets: asked, fans: parked)
  #expect(during.retake.isEmpty)
  #expect(during.faulty.isEmpty)
  let second = detector.observe(now: t0.addingTimeInterval(20), targets: asked, fans: parked)
  #expect(second.retake.isEmpty)
  #expect(second.faulty == [0], "still stopped after retaking")
}

@Test func fanStillTakenBackAfterTheRetakeIsLostToFirmware() {
  var detector = FanFaultDetector()
  let parked = [fan(0, rpm: 0, mode: .system), fan(1, rpm: 1600)]
  _ = detector.observe(now: t0, targets: asked, fans: parked)
  let first = detector.observe(now: t0.addingTimeInterval(10), targets: asked, fans: parked)
  #expect(first.retake == [0])
  #expect(first.lostToFirmware.isEmpty, "not before we've tried once")

  let second = detector.observe(now: t0.addingTimeInterval(20), targets: asked, fans: parked)
  #expect(second.faulty == [0])
  #expect(second.lostToFirmware == [0], "the caller backs off instead of renewing into a fight")
}

@Test func stoppedFanInManualModeIsNeverLostToFirmware() {
  var detector = FanFaultDetector()
  let stopped = [fan(0, rpm: 0), fan(1, rpm: 1600)]
  _ = detector.observe(now: t0, targets: asked, fans: stopped)
  let result = detector.observe(now: t0.addingTimeInterval(30), targets: asked, fans: stopped)
  #expect(result.faulty == [0])
  #expect(result.lostToFirmware.isEmpty, "suspected hardware: keep holding as before")
}

@Test func aSuccessfulRetakeClearsTheEpisodeAndRearmsIt() {
  var detector = FanFaultDetector()
  let parked = [fan(0, rpm: 0, mode: .system), fan(1, rpm: 1600)]
  _ = detector.observe(now: t0, targets: asked, fans: parked)
  let step1 = detector.observe(now: t0.addingTimeInterval(10), targets: asked, fans: parked)
  #expect(step1.retake == [0])

  let spinning = [fan(0, rpm: 1500), fan(1, rpm: 1600)]
  let step2 = detector.observe(now: t0.addingTimeInterval(14), targets: asked, fans: spinning)
  #expect(step2.faulty.isEmpty)

  // A later episode gets its own retake.
  _ = detector.observe(now: t0.addingTimeInterval(100), targets: asked, fans: parked)
  let step3 = detector.observe(now: t0.addingTimeInterval(110), targets: asked, fans: parked)
  #expect(step3.retake == [0])
}

@Test func unreadableModeOfAStoppedFanCountsAsFault() {
  var detector = FanFaultDetector()
  let stopped = [fan(0, rpm: 0, mode: nil), fan(1, rpm: 1600)]
  _ = detector.observe(now: t0, targets: asked, fans: stopped)
  let step1 = detector.observe(now: t0.addingTimeInterval(10), targets: asked, fans: stopped)
  #expect(step1.faulty == [0])
}

@Test func faultsOnlyConsiderFansWeAskedToSpin() {
  var detector = FanFaultDetector()
  // Fan 1 has no target, fan 0's target is below its minimum: neither is expected to turn.
  let fans = [fan(0, rpm: 0), fan(1, rpm: 0)]
  let targets = [FanTarget(fan: 0, rpm: 1000)]
  _ = detector.observe(now: t0, targets: targets, fans: fans)
  let step1 = detector.observe(now: t0.addingTimeInterval(30), targets: targets, fans: fans)
  #expect(step1.faulty.isEmpty)
}

@Test func releasingTheFansClearsFaults() {
  var detector = FanFaultDetector()
  let stopped = [fan(0, rpm: 0), fan(1, rpm: 1600)]
  _ = detector.observe(now: t0, targets: asked, fans: stopped)
  _ = detector.observe(now: t0.addingTimeInterval(10), targets: asked, fans: stopped)
  let cleared = detector.reset()
  #expect(cleared.cleared == [0])
  #expect(detector.faultyFans.isEmpty)
  // A new episode starts from scratch.
  let step1 = detector.observe(now: t0.addingTimeInterval(12), targets: asked, fans: stopped)
  #expect(step1.faulty.isEmpty)
}

// MARK: battery

private final class FakePower: PowerSourceReading {
  var value: Bool? = false
  var reads = 0
  func isOnBattery() -> Bool? {
    reads += 1
    return value
  }
}

@Test func powerSourceIsReadAtMostEveryFiveSeconds() {
  let source = FakePower()
  var poller = PowerSourcePoller(source: source)
  let step1 = poller.onBattery(now: t0)
  #expect(step1 == false)
  source.value = true
  let step2 = poller.onBattery(now: t0.addingTimeInterval(4))
  #expect(step2 == false, "cached")
  #expect(source.reads == 1)
  let step3 = poller.onBattery(now: t0.addingTimeInterval(5))
  #expect(step3 == true)
  #expect(source.reads == 2)
}

@Test func powerSourceKeepsTheLastValueWhenAReadFails() {
  let source = FakePower()
  source.value = true
  var poller = PowerSourcePoller(source: source)
  let step1 = poller.onBattery(now: t0)
  #expect(step1 == true)
  source.value = nil
  let step2 = poller.onBattery(now: t0.addingTimeInterval(6))
  #expect(step2 == true)
  poller.invalidate()
  source.value = false
  let step3 = poller.onBattery(now: t0.addingTimeInterval(7))
  #expect(step3 == false, "invalidate forces a fresh read")
}

@Test func batteryBiasShiftsTowardQuietOnlyWhenEnabledAndOnBattery() {
  #expect(BatteryBias.effective(0, onBattery: true, enabled: true) == -0.5)
  #expect(BatteryBias.effective(0, onBattery: true, enabled: false) == 0)
  #expect(BatteryBias.effective(0.5, onBattery: false, enabled: true) == 0.5)
  #expect(BatteryBias.effective(-0.75, onBattery: true, enabled: true) == -1)
}

private let rampFans = [
  FanState(index: 0, actualRPM: 1350, targetRPM: nil, minRPM: 1350, maxRPM: 5349, mode: .system, modeRaw: 3),
  FanState(index: 1, actualRPM: 1458, targetRPM: nil, minRPM: 1458, maxRPM: 5777, mode: .system, modeRaw: 3),
]

@Test func unpluggingTheChargerChangesTheSpeedGradually() {
  // Hot and steady; at t=120 the bias drops by the battery shift (and later comes back).
  let tuning = Tuning()
  let controller = Controller(tuning: tuning)
  var previous: [Double]?
  var maxUp = 0.0
  var maxDown = 0.0
  for t in 0..<300 {
    let bias = (120..<220).contains(t) ? BatteryBias.effective(0.5, onBattery: true, enabled: true) : 0.5
    let output = controller.step(ControlInput(
      time: Date(timeIntervalSince1970: Double(t)), temperature: 104, fans: rampFans, bias: bias))
    guard let targets = output.targets else { continue }
    let now = targets.map(\.rpm)
    if let previous {
      for (a, b) in zip(previous, now) {
        maxUp = max(maxUp, b - a)
        maxDown = max(maxDown, a - b)
      }
    }
    previous = now
  }
  #expect(maxUp <= tuning.rampUp + 1, "no jump when the bias changes")
  #expect(maxDown <= tuning.rampDown + 1)
}

@Test func controllerResetForgetsTheTemperatureHistory() {
  let controller = Controller()
  for t in 0..<120 {
    _ = controller.step(ControlInput(time: Date(timeIntervalSince1970: Double(t)), temperature: 100, fans: rampFans, bias: 0))
  }
  #expect(controller.isEngaged)

  controller.reset()
  #expect(!controller.isEngaged)
  // 10 minutes later (a sleep) the Mac is cool: the first reading must stand on its own, not blend with 100°C.
  let output = controller.step(ControlInput(time: Date(timeIntervalSince1970: 720), temperature: 60, fans: rampFans, bias: 0))
  #expect(output.temperature == 60)
  #expect(output.trend == 0)
  #expect(output.targets == nil)
}

// MARK: thermal protection

@Test func protectionIsReportedOncePerCooldown() {
  var tracker = ProtectionTracker()
  let until = t0.addingTimeInterval(60)
  let step1 = tracker.observe(cooldownUntil: until, now: t0.addingTimeInterval(2))
  #expect(step1)
  let step2 = tracker.active(now: t0.addingTimeInterval(3))
  #expect(step2 == until)
  let step3 = tracker.observe(cooldownUntil: until, now: t0.addingTimeInterval(32))
  #expect(!step3, "same cooldown, asked again")
  let step4 = tracker.observe(cooldownUntil: until.addingTimeInterval(0.4), now: t0.addingTimeInterval(33))
  #expect(!step4, "ISO 8601 rounds to seconds")
  let step5 = tracker.observe(cooldownUntil: nil, now: t0.addingTimeInterval(34))
  #expect(!step5)

  let step6 = tracker.active(now: until.addingTimeInterval(1))
  #expect(step6 == nil, "cleared when it ends")
  let step7 = tracker.observe(cooldownUntil: until.addingTimeInterval(200), now: until.addingTimeInterval(100))
  #expect(step7, "a new protection is a new event")
}

@Test func protectionFromHelperResponseCarriesCooldownEnd() {
  // End to end with the helper's own policy: the refusal after a protection release carries the end time.
  let h = Harness()
  let core = h.makeCore()
  _ = core.handle(HelperRequest(op: .apply, targets: [FanTarget(fan: 0, rpm: 2000)], ttlSeconds: 15, client: Identity.agentClient))
  h.hardware.hot = core.config.hotLimit + 1
  for _ in 0..<core.config.hotTicksRequired { core.tick() }

  let refused = core.handle(HelperRequest(op: .apply, targets: [FanTarget(fan: 0, rpm: 2000)], ttlSeconds: 15, client: Identity.agentClient))
  #expect(!refused.ok)
  #expect(refused.lastRelease?.reason == .protection)
  var tracker = ProtectionTracker()
  let step1 = tracker.observe(cooldownUntil: refused.cooldownUntil, now: h.clock.now)
  #expect(step1)
  #expect(tracker.until == h.clock.now.addingTimeInterval(core.config.cooldown))
}

// MARK: sleep and wake

@Test func aLongGapBetweenTicksCountsAsWakeAndSettles() {
  var wake = WakeTracker()
  #expect(wake.tickStarted(now: t0) == nil)
  wake.tickEnded(now: t0)
  #expect(wake.tickStarted(now: t0.addingTimeInterval(1)) == nil)
  wake.tickEnded(now: t0.addingTimeInterval(1))

  let later = t0.addingTimeInterval(1 + 600)
  #expect(wake.tickStarted(now: later) == 600)
  let step1 = wake.didWake(now: later)
  #expect(step1)
  #expect(wake.isSettling(now: later.addingTimeInterval(1)))
  #expect(!wake.isSettling(now: later.addingTimeInterval(3.1)))
}

@Test func aTickThatBlockedTalkingToTheHelperIsNotASleep() {
  var wake = WakeTracker()
  wake.tickEnded(now: t0)
  // The tick started 1 s after the last one ended, even though it ran for 15 s itself.
  #expect(wake.tickStarted(now: t0.addingTimeInterval(1)) == nil)
  wake.tickEnded(now: t0.addingTimeInterval(16))
  #expect(wake.tickStarted(now: t0.addingTimeInterval(17)) == nil)
}

@Test func theNotificationAndTheGapAreTheSameWake() {
  var wake = WakeTracker()
  wake.tickEnded(now: t0)
  let later = t0.addingTimeInterval(300)
  let step1 = wake.didWake(now: later)
  #expect(step1, "notification first")
  #expect(wake.tickStarted(now: later.addingTimeInterval(0.5)) == nil, "the gap isn't reported again")
  let step2 = wake.didWake(now: later.addingTimeInterval(1))
  #expect(!step2, "nor a repeated notification")
  // A wake long after is a new one.
  let step3 = wake.didWake(now: later.addingTimeInterval(400))
  #expect(step3)
}
