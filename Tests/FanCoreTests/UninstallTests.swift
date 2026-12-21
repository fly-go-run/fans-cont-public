import Foundation
import Testing

@testable import FanCore

private struct Boom: LocalizedError {
  var errorDescription: String? { "boom" }
}

@Test func stepsRunInTheSafeOrder() {
  var ran: [Uninstall.Step] = []
  let report = Uninstall.run { ran.append($0) }
  #expect(report.succeeded)
  #expect(!report.helperKept)
  // The agent goes first so it can't take the fans back; the helper's registration goes after it has been told to leave.
  #expect(ran == [.stopAgent, .releaseFans, .stopHelper, .removeHelper, .removeLoginItem, .removeCommandLine])
}

@Test func aFailingStepDoesNotStopTheOthers() {
  var ran: [Uninstall.Step] = []
  let report = Uninstall.run { step in
    ran.append(step)
    if step == .stopAgent || step == .removeLoginItem { throw Boom() }
  }
  #expect(ran.count == Uninstall.Step.allCases.count)
  #expect(report.failures.map(\.step) == [.stopAgent, .removeLoginItem])
  #expect(report.failures.allSatisfy { $0.message == "boom" })
  #expect(!report.helperKept)
}

@Test func fansNotConfirmedBackKeepsTheHelperSoItCanRecoverThem() {
  var ran: [Uninstall.Step] = []
  let report = Uninstall.run { step in
    ran.append(step)
    if step == .releaseFans { throw Boom() }
  }
  #expect(ran == [.stopAgent, .releaseFans, .removeLoginItem, .removeCommandLine])
  #expect(report.helperKept)
  #expect(report.failures.map(\.step) == [.releaseFans])
  #expect(Uninstall.finishedTitle(report) == "卸载未完成")
  let text = Uninstall.finishedText(report)
  #expect(text.contains("风扇未能交还 macOS"))
  #expect(text.contains("已保留后台助手"))
  #expect(!text.contains("拖到废纸篓"), "the app must stay until the helper has recovered the fans")
}

@Test func everyStepFailingStillRunsTheRest() {
  var ran: [Uninstall.Step] = []
  let report = Uninstall.run { step in
    ran.append(step)
    throw Boom()
  }
  // The helper's two steps are skipped once the fans are in doubt.
  #expect(ran == [.stopAgent, .releaseFans, .removeLoginItem, .removeCommandLine])
  #expect(report.failures.count == ran.count)
  #expect(Uninstall.finishedText(report).contains("移除登录项"))
  #expect(!Uninstall.finishedText(report).contains("交还风扇"), "not repeated")
}

@Test func finishedTextMentionsFailuresOnlyWhenThereAreSome() {
  let clean = Uninstall.Report(failures: [], helperKept: false)
  #expect(Uninstall.finishedTitle(clean) == "已卸载")
  #expect(Uninstall.finishedText(clean) == "把 FansCont 从“应用程序”拖到废纸篓即可。")
  let text = Uninstall.finishedText(
    Uninstall.Report(
      failures: [
        Uninstall.Failure(step: .removeHelper, message: "x"), Uninstall.Failure(step: .removeLoginItem, message: "y"),
      ], helperKept: false))
  #expect(text.hasPrefix("把 FansCont 从“应用程序”拖到废纸篓即可。"))
  #expect(text.contains("移除后台助手、移除登录项"))
}

@Test func confirmationSaysWhatHappensToFansAndSettings() {
  #expect(Uninstall.confirmText == "卸载会停止自动控制、移除后台服务，风扇交还 macOS。设置文件会保留。")
}

@Test func onlyLinksIntoAFansContAppAreRemoved() {
  #expect(Uninstall.isOurCommandLineLink(destination: "/Applications/FansCont.app/Contents/MacOS/fan"))
  #expect(Uninstall.isOurCommandLineLink(destination: "/Users/x/build/FansCont.app/Contents/MacOS/fan"))
  #expect(!Uninstall.isOurCommandLineLink(destination: "/opt/homebrew/bin/fan"))
  #expect(!Uninstall.isOurCommandLineLink(destination: "/Applications/Other.app/Contents/MacOS/fan"))
}

// MARK: confirming the fans are back

@Test func onlyEveryFanInSystemModeCountsAsHandedBack() {
  typealias Check = Uninstall.HandBack
  #expect(Check.check(modes: [.system, .system], others: []) == .confirmed)
  #expect(Check.check(modes: [.system], others: ["TG Pro"]) == .confirmed, "a program merely running changes nothing")
  #expect(Check.check(modes: [], others: []) == .confirmed, "no fans, nothing to hold")
}

@Test func anythingShortOfAClearSystemModeIsNotConfirmed() {
  typealias Check = Uninstall.HandBack
  #expect(Check.check(modes: nil, others: []) == .unconfirmed, "SMC unreadable")
  #expect(Check.check(modes: nil, others: ["TG Pro"]) == .unconfirmed, "not even with a program running")
  #expect(Check.check(modes: [.system, nil], others: []) == .unconfirmed, "unknown mode")
  #expect(Check.check(modes: [.system, .other(7)], others: []) == .unconfirmed)
  #expect(Check.check(modes: [.manual, .system], others: []) == .unconfirmed)
  #expect(Check.check(modes: [.manual, nil], others: ["TG Pro"]) == .unconfirmed, "unknown wins over blaming someone")
}

@Test func stillManualWithAnotherFanProgramRunningNamesIt() {
  #expect(Uninstall.HandBack.check(modes: [.manual, .manual], others: ["TG Pro", "Macs Fan Control"]) == .heldByOthers(["TG Pro", "Macs Fan Control"]))
}

@Test func aFanProgramHoldingTheFansKeepsTheHelperAndAsksToQuitIt() {
  var ran: [Uninstall.Step] = []
  let report = Uninstall.run { step in
    ran.append(step)
    if step == .releaseFans { throw Uninstall.FansHeldByOthers(names: ["TG Pro"]) }
  }
  #expect(report.helperKept)
  #expect(report.blockedBy == ["TG Pro"])
  #expect(!ran.contains(.stopHelper) && !ran.contains(.removeHelper))
  let text = Uninstall.finishedText(report)
  #expect(text.contains("请先退出 TG Pro"))
  #expect(!text.contains("风扇未能交还"))
  #expect(Uninstall.finishedTitle(report) == "卸载未完成")

  let plain = Uninstall.run { step in if step == .releaseFans { throw Boom() } }
  #expect(plain.blockedBy.isEmpty)
  #expect(Uninstall.finishedText(plain).contains("风扇未能交还 macOS"))
}
