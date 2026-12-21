import Foundation
import Testing

@testable import FanCore

private let now = Date(timeIntervalSince1970: 1_800_000_000)

private func state(cooldown: TimeInterval? = nil, faults: [Int]? = nil) -> AgentState {
  AgentState(
    updatedAt: now, mode: .system, reason: "", temperature: 70, trend: 0, level: nil, targets: nil, bias: 0, pid: 1,
    cooldownUntil: cooldown.map { now.addingTimeInterval($0) }, fanFault: faults)
}

@Test func nothingIsReportedAboutWhatWasAlreadyGoingOnAtLaunch() {
  var tracker = AlertTracker()
  #expect(tracker.update(state: state(cooldown: 40, faults: [0]), now: now).isEmpty)
  #expect(tracker.update(state: state(cooldown: 40, faults: [0]), now: now.addingTimeInterval(5)).isEmpty)
}

@Test func aNewCooldownIsReportedOnceAndCarriesTheTimeLeft() {
  var tracker = AlertTracker()
  _ = tracker.update(state: state(), now: now)
  let until = now.addingTimeInterval(60)
  let first = tracker.update(state: state(cooldown: 60), now: now.addingTimeInterval(5))
  #expect(first == [.protection(until: until)])
  #expect(first[0].title == "过热保护已触发")
  #expect(first[0].body(now: now.addingTimeInterval(5)) == "风扇已交给 macOS 散热，1 分钟内恢复")
  // The same event keeps showing up in every poll, even after it has ended.
  #expect(tracker.update(state: state(cooldown: 60), now: now.addingTimeInterval(10)).isEmpty)
  #expect(tracker.update(state: state(cooldown: 60), now: now.addingTimeInterval(70)).isEmpty)
  #expect(tracker.update(state: state(), now: now.addingTimeInterval(75)).isEmpty)
  // The next one is a new event.
  let again = tracker.update(state: state(cooldown: 200), now: now.addingTimeInterval(140))
  #expect(again == [.protection(until: now.addingTimeInterval(200))])
}

@Test func cooldownTimeLeftIsPhrasedLikeThePopup() {
  #expect(AlertTracker.Alert.protection(until: now.addingTimeInterval(20)).body(now: now).hasSuffix("1 分钟内恢复"))
  #expect(AlertTracker.Alert.protection(until: now.addingTimeInterval(55)).body(now: now).hasSuffix("1 分钟内恢复"))
  #expect(AlertTracker.Alert.protection(until: now.addingTimeInterval(170)).body(now: now).hasSuffix("约\u{00A0}3\u{00A0}分钟后恢复"))
}

@Test func aSlightlyDifferentTimestampForTheSameCooldownIsNotNew() {
  var tracker = AlertTracker()
  _ = tracker.update(state: state(), now: now)
  #expect(tracker.update(state: state(cooldown: 60), now: now).count == 1)
  #expect(tracker.update(state: state(cooldown: 60.9), now: now.addingTimeInterval(5)).isEmpty)
}

@Test func anExpiredCooldownIsNotReported() {
  var tracker = AlertTracker()
  _ = tracker.update(state: state(), now: now)
  #expect(tracker.update(state: state(cooldown: -3), now: now).isEmpty)
}

@Test func aFanFaultIsReportedWhenItAppearsAndAgainAfterItClears() {
  var tracker = AlertTracker()
  _ = tracker.update(state: state(), now: now)
  let first = tracker.update(state: state(faults: [1]), now: now.addingTimeInterval(5))
  #expect(first == [.fanFault([1])])
  #expect(first[0].title == "风扇 2 转速异常")
  #expect(first[0].body(now: now) == "如果反复出现，请检查散热或联系售后。")
  #expect(tracker.update(state: state(faults: [1]), now: now.addingTimeInterval(10)).isEmpty)
  #expect(tracker.update(state: state(faults: []), now: now.addingTimeInterval(15)).isEmpty)
  #expect(tracker.update(state: state(faults: [1]), now: now.addingTimeInterval(20)) == [.fanFault([1])])
}

@Test func anotherFanJoiningIsNewButOneRecoveringIsNot() {
  var tracker = AlertTracker()
  _ = tracker.update(state: state(), now: now)
  _ = tracker.update(state: state(faults: [0]), now: now)
  #expect(tracker.update(state: state(faults: [0, 1]), now: now) == [.fanFault([0, 1])])
  #expect(tracker.update(state: state(faults: [1]), now: now).isEmpty)
  #expect(tracker.update(state: state(faults: [1]), now: now).isEmpty)
}

@Test func aMissingStateChangesNothing() {
  var tracker = AlertTracker()
  _ = tracker.update(state: state(cooldown: 60, faults: [0]), now: now)
  #expect(tracker.update(state: nil, now: now.addingTimeInterval(5)).isEmpty)
  #expect(tracker.update(state: state(cooldown: 60, faults: [0]), now: now.addingTimeInterval(10)).isEmpty)
}

@Test func theAgentComingUpAfterTheAppDoesNotReplayItsOldEventsEither() {
  var tracker = AlertTracker()
  #expect(tracker.update(state: nil, now: now).isEmpty)
  #expect(tracker.update(state: state(faults: [0]), now: now.addingTimeInterval(5)).isEmpty, "first sight primes")
}

@Test func faultAndCooldownTogetherGiveTwoAlerts() {
  var tracker = AlertTracker()
  _ = tracker.update(state: state(), now: now)
  let alerts = tracker.update(state: state(cooldown: 60, faults: [0]), now: now)
  #expect(alerts.count == 2)
}
