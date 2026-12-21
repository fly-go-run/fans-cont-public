import Foundation
import Testing

@testable import FanCore

private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

// MARK: smoother

@Test func smootherStartsFromTheFirstRawReading() {
  var smoother = TemperatureSmoother()
  let first = smoother.add(80, at: t0)
  #expect(first == 80)
}

@Test func smootherUsesAlphaFromTheRealInterval() {
  var smoother = TemperatureSmoother(timeConstant: 6)
  _ = smoother.add(70, at: t0)
  let after2 = smoother.add(80, at: t0.addingTimeInterval(2))
  #expect(abs(after2 - (70 + (1 - exp(-2.0 / 6)) * 10)) < 1e-9)
  // Same step in one go from 70 gives a different alpha for 4 s.
  var other = TemperatureSmoother(timeConstant: 6)
  _ = other.add(70, at: t0)
  let after4 = other.add(80, at: t0.addingTimeInterval(4))
  #expect(after4 > after2)
}

@Test func smootherMatchesTheControllerConstant() {
  #expect(TemperatureSmoother().timeConstant == Tuning().smoothing)
}

@Test func smootherDampsTheTwoSecondSawtooth() {
  var smoother = TemperatureSmoother()
  var shown: [Double] = []
  for i in 0..<20 {
    shown.append(smoother.add(i.isMultiple(of: 2) ? 77 : 87, at: t0.addingTimeInterval(Double(i) * 2)))
  }
  let swing = shown.suffix(10).max()! - shown.suffix(10).min()!
  #expect(swing < 4)
}

@Test func smootherStartsOverAfterALongGap() {
  var smoother = TemperatureSmoother()
  _ = smoother.add(60, at: t0)
  let afterGap = smoother.add(90, at: t0.addingTimeInterval(31))
  #expect(afterGap == 90)
  // A gap at the limit still smooths.
  let atLimit = smoother.add(70, at: t0.addingTimeInterval(61))
  #expect(atLimit != 70)
}

@Test func smootherIgnoresAClockThatWentBackwards() {
  var smoother = TemperatureSmoother()
  _ = smoother.add(60, at: t0)
  let back = smoother.add(90, at: t0.addingTimeInterval(-5))
  #expect(back == 90)
}

// MARK: state write gate

private func write(_ gate: inout StateWriteGate, _ state: AgentState, force: Bool = false) -> Bool {
  gate.shouldWrite(state, force: force)
}

private func state(
  _ mode: AgentState.Mode = .holding, level: Int? = 2, temperature: Double? = 90.2, at seconds: TimeInterval = 0
) -> AgentState {
  AgentState(
    updatedAt: t0.addingTimeInterval(seconds), mode: mode, reason: "", temperature: temperature, trend: nil,
    level: level, targets: nil, bias: 0, pid: 1)
}

@Test func gateWritesTheFirstState() {
  var gate = StateWriteGate()
  #expect(write(&gate, state()))
}

@Test func gateSkipsUnchangedStateUntilTheRefreshInterval() {
  var gate = StateWriteGate(refresh: 5)
  _ = write(&gate, state(at: 0))
  #expect(!write(&gate, state(temperature: 90.4, at: 1)))
  #expect(!write(&gate, state(temperature: 89.8, at: 4.9)))
  #expect(write(&gate, state(temperature: 90.0, at: 5)))
}

@Test func gateWritesWhenTheRoundedTemperatureChanges() {
  var gate = StateWriteGate()
  _ = write(&gate, state(temperature: 90.4, at: 0))
  #expect(write(&gate, state(temperature: 90.6, at: 1)))
  // Compared against what was last written, not against the previous tick.
  #expect(!write(&gate, state(temperature: 91.2, at: 2)))
  #expect(write(&gate, state(temperature: 92.0, at: 3)))
}

@Test func gateTreatsMissingTemperatureAsAValue() {
  var gate = StateWriteGate()
  _ = write(&gate, state(.off, level: nil, temperature: nil, at: 0))
  #expect(!write(&gate, state(.off, level: nil, temperature: nil, at: 1)))
  #expect(write(&gate, state(.off, level: nil, temperature: 70, at: 2)))
  #expect(write(&gate, state(.off, level: nil, temperature: nil, at: 3)))
}

@Test func gateWritesOnModeOrLevelChangeAndWhenForced() {
  var gate = StateWriteGate()
  _ = write(&gate, state(.holding, level: 2, at: 0))
  #expect(write(&gate, state(.holding, level: 3, at: 1)))
  #expect(write(&gate, state(.system, level: nil, at: 2)))
  #expect(!write(&gate, state(.system, level: nil, at: 3)))
  #expect(write(&gate, state(.system, level: nil, at: 3.5), force: true))
}

// MARK: skipping the die scan

@Test func agentReportsTemperatureOnlyWhenAliveAndNonNil() {
  let now = Date()
  func make(_ temperature: Double?, age: TimeInterval, pid: Int32 = getpid()) -> AgentState {
    AgentState(
      updatedAt: now.addingTimeInterval(-age), mode: .system, reason: "", temperature: temperature, trend: nil,
      level: nil, targets: nil, bias: 0, pid: pid)
  }
  #expect(make(70, age: 1).reportsTemperature(now: now))
  #expect(!make(nil, age: 1).reportsTemperature(now: now))
  #expect(!make(70, age: 30).reportsTemperature(now: now))
  #expect(!make(70, age: 1, pid: Int32.max).reportsTemperature(now: now))
}
