import Foundation
import Testing

@testable import FanCore

final class FakeHardware: FanHardware {
  var fans: [FanState] = [
    FanState(index: 0, actualRPM: 0, targetRPM: 0, minRPM: 1350, maxRPM: 5349, mode: .system, modeRaw: 3),
    FanState(index: 1, actualRPM: 0, targetRPM: 0, minRPM: 1458, maxRPM: 5777, mode: .system, modeRaw: 3),
  ]
  var hot: Double = 70
  var failTakeManual = false
  var failReleaseAll = false
  var failReadFans = false
  var releaseCount = 0
  /// Called inside `takeManual`, e.g. to let the clock run while the unlock "takes time".
  var onTakeManual: (() -> Void)?

  func readFans() throws -> [FanState] {
    if failReadFans { throw FanControlError.smc("read failed") }
    return fans
  }

  func hotspot() -> SensorReading? {
    SensorReading(key: "Tp01", type: "flt", value: hot)
  }

  func takeManual(_ indexes: [Int]) throws {
    onTakeManual?()
    if failTakeManual { throw FanControlError.smc("rejected") }
    for index in indexes { set(index, mode: .manual) }
  }

  func writeTarget(fan: Int, rpm: Double) throws {
    let old = fans[fan]
    fans[fan] = FanState(
      index: fan, actualRPM: old.actualRPM, targetRPM: rpm,
      minRPM: old.minRPM, maxRPM: old.maxRPM, mode: old.mode, modeRaw: old.modeRaw)
  }

  func releaseAll() throws {
    releaseCount += 1
    if failReleaseAll { throw FanControlError.smc("release rejected") }
    for index in fans.indices { set(index, mode: .system) }
  }

  func set(_ index: Int, mode: FanMode) {
    let old = fans[index]
    fans[index] = FanState(
      index: index, actualRPM: old.actualRPM, targetRPM: old.targetRPM,
      minRPM: old.minRPM, maxRPM: old.maxRPM, mode: mode, modeRaw: mode == .manual ? 1 : 3)
  }
}

final class MemoryMarker: LeaseMarker {
  var stored: Lease?
  var exists: Bool { stored != nil }
  func write(_ lease: Lease) { stored = lease }
  func remove() { stored = nil }
}

final class Clock {
  var now = Date(timeIntervalSince1970: 1_000_000)
  func advance(_ seconds: TimeInterval) { now = now.addingTimeInterval(seconds) }
}

struct Harness {
  let hardware = FakeHardware()
  let marker = MemoryMarker()
  let clock = Clock()
  var conflicts: [ConflictingProcess] = []

  func makeCore() -> HelperCore {
    let clock = clock
    let conflicts = conflicts
    return HelperCore(hardware: hardware, marker: marker, conflicts: { conflicts }, now: { clock.now })
  }
}

/// Bundle identifiers by app folder, as the Info.plist files say (the paths below needn't exist).
let testBundleIDs = [
  "/Applications/TG Pro.app": "com.tunabellysoftware.tgpro",
  "/Applications/Macs Fan Control.app": "com.crystalidea.macsfancontrol",
  "/Users/me/Applications/TG Pro copy.app": "com.tunabellysoftware.tgpro",
  "/Applications/smcFanControl.app": "com.eidac.smcFanControl2",
  "/Applications/Stats.app": "eu.exelban.Stats",
  "/Applications/Safari.app": "com.apple.Safari",
  "/Applications/TG Pro.app/Contents/Library/LoginItems/TGProLaunchHelper.app": "com.tunabellysoftware.tgprolaunchhelper",
]

func process(_ path: String, pid: Int32 = 42) -> ConflictingProcess {
  ConflictingProcess(pid: pid, path: path, bundleID: { testBundleIDs[$0] })
}

let tgProApp = process("/Applications/TG Pro.app/Contents/MacOS/TG Pro")
let mfcHelper = process("/Library/PrivilegedHelperTools/com.crystalidea.macsfancontrol.smcwrite", pid: 837)
let strangeHelper = process("/Library/PrivilegedHelperTools/com.example.SuperFanTool", pid: 99)

func apply(_ core: HelperCore, _ targets: [FanTarget], ttl: Double = 60) -> HelperResponse {
  core.handle(HelperRequest(op: .apply, targets: targets, ttlSeconds: ttl, client: "test"))
}

@Test func applyTakesManualAndClampsToHardwareRange() {
  let h = Harness()
  let core = h.makeCore()
  let response = apply(core, [FanTarget(fan: 0, rpm: 99_999), FanTarget(fan: 1, rpm: 10)])

  #expect(response.ok)
  #expect(response.lease?.targets == [FanTarget(fan: 0, rpm: 5349), FanTarget(fan: 1, rpm: 1458)])
  #expect(h.hardware.fans.allSatisfy { $0.mode == .manual })
  #expect(h.marker.exists)
}

@Test func leaseExpiresAndReleases() {
  let h = Harness()
  let core = h.makeCore()
  _ = apply(core, [FanTarget(fan: 0, rpm: 3000)], ttl: 30)

  h.clock.advance(29)
  core.tick()
  #expect(core.isHoldingFans)

  h.clock.advance(2)
  core.tick()
  #expect(!core.isHoldingFans)
  #expect(core.lastRelease?.reason == .expired)
  #expect(h.hardware.fans.allSatisfy { $0.mode == .system })
  #expect(!h.marker.exists)
}

@Test func renewKeepsAcquiredTimeAndExtendsExpiry() {
  let h = Harness()
  let core = h.makeCore()
  let first = apply(core, [FanTarget(fan: 0, rpm: 3000)], ttl: 10)
  h.clock.advance(8)
  let second = apply(core, [FanTarget(fan: 0, rpm: 3200)], ttl: 10)

  #expect(second.lease?.acquiredAt == first.lease?.acquiredAt)
  #expect(second.lease?.expiresAt == h.clock.now.addingTimeInterval(10))
  h.clock.advance(8)
  core.tick()
  #expect(core.isHoldingFans)
}

@Test func hotspotTriggersProtectionAfterConsecutiveTicksThenCooldown() {
  let h = Harness()
  let core = h.makeCore()
  _ = apply(core, [FanTarget(fan: 0, rpm: 2000)])
  let limit = core.config.hotLimit

  h.hardware.hot = limit + 1
  for _ in 1..<core.config.hotTicksRequired { core.tick() }
  #expect(core.isHoldingFans, "short spikes are normal")
  h.hardware.hot = limit - 10
  core.tick()
  h.hardware.hot = limit + 1
  for _ in 1..<core.config.hotTicksRequired { core.tick() }
  #expect(core.isHoldingFans, "counter resets after a normal reading")
  core.tick()
  #expect(!core.isHoldingFans)
  #expect(core.lastRelease?.reason == .protection)

  let refused = apply(core, [FanTarget(fan: 0, rpm: 2000)])
  #expect(!refused.ok)
  #expect(refused.cooldownUntil != nil)

  h.clock.advance(61)
  #expect(apply(core, [FanTarget(fan: 0, rpm: 2000)]).ok)
}

@Test func refusesWhenAnotherControllerIsRunning() {
  var h = Harness()
  h.conflicts = [tgProApp]
  let core = h.makeCore()
  let response = apply(core, [FanTarget(fan: 0, rpm: 3000)])

  #expect(!response.ok)
  #expect(response.error?.contains("TG Pro") == true)
  #expect(h.hardware.fans.allSatisfy { $0.mode == .system })
  #expect(!h.marker.exists)
}

@Test func refusesWhenFansAreAlreadyManualWithoutOurLease() {
  let h = Harness()
  h.hardware.set(0, mode: .manual)
  let core = h.makeCore()
  #expect(!apply(core, [FanTarget(fan: 1, rpm: 3000)]).ok)
}

@Test func allowsReacquireRightAfterOwnRelease() {
  let h = Harness()
  let core = h.makeCore()
  _ = apply(core, [FanTarget(fan: 0, rpm: 3000)])
  _ = core.handle(HelperRequest(op: .release))
  h.hardware.set(0, mode: .manual)  // firmware still reports manual for a few seconds
  #expect(apply(core, [FanTarget(fan: 0, rpm: 3000)]).ok)
}

@Test func detectsReclaimOnlyAfterGracePeriod() {
  let h = Harness()
  let core = h.makeCore()
  _ = apply(core, [FanTarget(fan: 0, rpm: 3000)])
  h.hardware.set(0, mode: .system)

  h.clock.advance(5)
  core.tick()
  #expect(core.isHoldingFans)

  h.clock.advance(15)
  core.tick()
  #expect(!core.isHoldingFans)
  #expect(core.lastRelease?.reason == .reclaimed)
}

@Test func startupReleasesWhenMarkerLeftByCrashedHelper() {
  let h = Harness()
  h.marker.stored = Lease(client: "old", targets: [], acquiredAt: h.clock.now, expiresAt: h.clock.now)
  let core = h.makeCore()
  core.start()

  #expect(h.hardware.releaseCount == 1)
  #expect(!h.marker.exists)
  #expect(core.lastRelease?.reason == .recovered)
}

@Test func failedUnlockLeavesFansWithSystem() {
  let h = Harness()
  h.hardware.failTakeManual = true
  let core = h.makeCore()
  let response = apply(core, [FanTarget(fan: 0, rpm: 3000)])

  #expect(!response.ok)
  #expect(!core.isHoldingFans)
  #expect(h.hardware.releaseCount == 1)
  #expect(core.lastRelease?.reason == .failed)
  #expect(!h.marker.exists)
}

@Test func sleepAndTerminateRelease() {
  let h = Harness()
  let core = h.makeCore()
  _ = apply(core, [FanTarget(fan: 0, rpm: 3000)])
  core.willSleep()
  #expect(core.lastRelease?.reason == .sleep)

  _ = apply(core, [FanTarget(fan: 0, rpm: 3000)])
  core.terminate()
  #expect(core.lastRelease?.reason == .terminated)
  #expect(!core.isHoldingFans)
}

@Test func rejectsBadRequests() {
  let h = Harness()
  let core = h.makeCore()
  #expect(!apply(core, []).ok)
  #expect(!apply(core, [FanTarget(fan: 5, rpm: 3000)]).ok)
  #expect(!apply(core, [FanTarget(fan: 0, rpm: 3000), FanTarget(fan: 0, rpm: 2000)]).ok)
  #expect(!apply(core, [FanTarget(fan: 0, rpm: .nan)]).ok)
  #expect(!apply(core, [FanTarget(fan: 0, rpm: 3000)], ttl: 0).ok)
  #expect(!apply(core, [FanTarget(fan: 0, rpm: 3000)], ttl: 5 * 3600).ok)
  #expect(!core.isHoldingFans)
}

@Test func conflictScannerSeparatesMainAppsFromBackgroundComponents() {
  func kind(_ path: String) -> ConflictingProcess.Kind? {
    ConflictScanner.classify(path: path, ownPrefix: Identity.bundleID, bundleID: { testBundleIDs[$0] })
  }
  // Main apps: what blocks FansCont.
  #expect(kind("/Applications/Macs Fan Control.app/Contents/MacOS/Macs Fan Control") == .app)
  #expect(kind("/Applications/TG Pro.app/Contents/MacOS/TG Pro") == .app)
  #expect(kind("/Applications/smcFanControl.app/Contents/MacOS/smcFanControl") == .app)
  #expect(kind("/Users/me/Applications/TG Pro copy.app/Contents/MacOS/TG Pro") == .app, "found by bundle identifier, not by folder name")
  // Stats is left out on purpose; its app running says nothing about the fans.
  #expect(kind("/Applications/Stats.app/Contents/MacOS/Stats") == nil)
  // A login-item helper inside a fan program's bundle has its own identifier.
  #expect(kind("/Applications/TG Pro.app/Contents/Library/LoginItems/TGProLaunchHelper.app/Contents/MacOS/TGProLaunchHelper") == nil)
  // Background components: resident without anyone using the app.
  #expect(kind("/Library/PrivilegedHelperTools/com.tunabellysoftware.TGFanHelper") == .helper)
  #expect(kind("/Library/PrivilegedHelperTools/com.crystalidea.macsfancontrol.smcwrite") == .helper)
  #expect(kind("/Library/PrivilegedHelperTools/eu.exelban.Stats.SMC.Helper") == .helper, "unknown, but its name says SMC")
  #expect(kind("/Library/PrivilegedHelperTools/com.example.SuperFanTool") == .helper)
  // Not fan programs, or ours.
  #expect(kind("/Applications/FansCont.app/Contents/MacOS/fanhelperd") == nil)
  #expect(kind("/Library/PrivilegedHelperTools/com.liuxu.fanscont.helper") == nil)
  #expect(kind("/Applications/Safari.app/Contents/MacOS/Safari") == nil)
  #expect(kind("/Library/PrivilegedHelperTools/com.example.ProxyHelper") == nil)
  #expect(kind("/Applications/Some Fan Thing.app/Contents/MacOS/Some Fan Thing") == nil, "unknown apps are caught by manual mode, not by name")
}

@Test func knownPrograms() {
  #expect(tgProApp.isKnown)
  #expect(tgProApp.displayName == "TG Pro")
  #expect(mfcHelper.isKnown)
  #expect(mfcHelper.displayName == "Macs Fan Control")
  #expect(process("/Users/me/Applications/TG Pro copy.app/Contents/MacOS/TG Pro").displayName == "TG Pro")
  #expect(!strangeHelper.isKnown)
  #expect(strangeHelper.kind == .helper)
  #expect(strangeHelper.displayName == "com.example.SuperFanTool")
}

@Test func bundleIdentifiersAreReadFromInfoPlistOnceAndCached() throws {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent("fanscont-test-\(UUID().uuidString)")
  let app = root.appendingPathComponent("Renamed Fan App.app")
  try FileManager.default.createDirectory(at: app.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
  let plist: [String: Any] = ["CFBundleIdentifier": "com.crystalidea.macsfancontrol"]
  try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
    .write(to: app.appendingPathComponent("Contents/Info.plist"))
  defer { try? FileManager.default.removeItem(at: root) }

  let path = app.path + "/Contents/MacOS/Renamed"
  #expect(ConflictScanner.classify(path: path) == .app)
  #expect(ConflictingProcess(pid: 1, path: path).displayName == "Macs Fan Control")
  // Cached: still answered after the file is gone.
  try FileManager.default.removeItem(at: app)
  #expect(AppBundleIDs.lookup(appPath: app.path) == "com.crystalidea.macsfancontrol")
  // An app that isn't there has no identifier.
  #expect(AppBundleIDs.lookup(appPath: "/nonexistent/Nothing.app") == nil)
}

@Test func processKindFollowsItsPath() {
  #expect(tgProApp.kind == .app)
  #expect(mfcHelper.kind == .helper)
}

@Test func aLeftoverComponentOfAKnownProgramDoesNotBlockAndDoesNotCountAsHoldingTheFans() {
  var h = Harness()
  h.conflicts = [mfcHelper]
  let core = h.makeCore()
  #expect(apply(core, [FanTarget(fan: 0, rpm: 3000)]).ok)
  #expect(core.isHoldingFans)

  // Fans left in manual mode, nobody holds a lease, only the leftover component is around: take over anyway.
  var stuck = Harness()
  stuck.conflicts = [mfcHelper]
  stuck.hardware.set(0, mode: .manual)
  let second = stuck.makeCore()
  #expect(apply(second, [FanTarget(fan: 0, rpm: 3000)]).ok)
  #expect(second.isHoldingFans)
}

@Test func anUnknownComponentWithManualFansStillMeansSomeoneElseHasThem() {
  var h = Harness()
  h.conflicts = [strangeHelper]
  h.hardware.set(0, mode: .manual)
  let core = h.makeCore()
  #expect(!apply(core, [FanTarget(fan: 0, rpm: 3000)]).ok)

  // Alongside a known leftover it is still "someone", and so is a lone unknown app-less setup with nothing running.
  var both = Harness()
  both.conflicts = [mfcHelper, strangeHelper]
  both.hardware.set(0, mode: .manual)
  #expect(!apply(both.makeCore(), [FanTarget(fan: 0, rpm: 3000)]).ok)
  let none = Harness()
  none.hardware.set(0, mode: .manual)
  #expect(!apply(none.makeCore(), [FanTarget(fan: 0, rpm: 3000)]).ok, "nothing known running: could be any program")

  // The unknown component with fans in system mode doesn't block.
  var idle = Harness()
  idle.conflicts = [strangeHelper]
  #expect(apply(idle.makeCore(), [FanTarget(fan: 0, rpm: 3000)]).ok)
}

@Test func strayManualFansWithOnlyALeftoverComponentAreCleanedUp() {
  var h = Harness()
  h.conflicts = [mfcHelper]
  h.hardware.set(0, mode: .manual)
  let core = h.makeCore()
  #expect(core.handle(HelperRequest(op: .release, client: "test")).ok)
  #expect(h.hardware.releaseCount == 1, "a leftover component steers nothing")

  var h2 = Harness()
  h2.conflicts = [mfcHelper]
  h2.hardware.set(0, mode: .manual)
  let woken = h2.makeCore()
  woken.didWake()
  h2.clock.advance(woken.config.wakeCheckDelay + 0.5)
  woken.tick()
  #expect(h2.hardware.releaseCount == 1)

  var h3 = Harness()
  h3.conflicts = [strangeHelper]
  h3.hardware.set(0, mode: .manual)
  let other = h3.makeCore()
  #expect(other.handle(HelperRequest(op: .release, client: "test")).ok)
  #expect(h3.hardware.releaseCount == 0, "an unknown component might be steering them")
}

@Test func conflictStartingWhileHoldingReleasesAtTheNextRenewal() {
  var running: [ConflictingProcess] = []
  let h = Harness()
  let core = HelperCore(hardware: h.hardware, marker: h.marker, conflicts: { running }, now: { h.clock.now })
  #expect(apply(core, [FanTarget(fan: 0, rpm: 3000)]).ok)
  #expect(h.hardware.fans[0].mode == .manual)

  // The other program's app starts; the agent renews five seconds later.
  running = [tgProApp]
  h.clock.advance(5)
  let refused = apply(core, [FanTarget(fan: 0, rpm: 3100)])
  #expect(!refused.ok)
  #expect(refused.lease == nil, "given back at once, not left to run out")
  #expect(!core.isHoldingFans)
  #expect(h.hardware.fans.allSatisfy { $0.mode == .system })
  #expect(!h.marker.exists)
  #expect(core.lastRelease?.reason == .reclaimed)
  #expect(core.lastRelease?.detail == "TG Pro started")
}

@Test func aFailedReleaseAfterAConflictIsRetriedUntilItWorks() {
  var running: [ConflictingProcess] = []
  let h = Harness()
  let core = HelperCore(hardware: h.hardware, marker: h.marker, conflicts: { running }, now: { h.clock.now })
  #expect(apply(core, [FanTarget(fan: 0, rpm: 3000)]).ok)
  #expect(!core.hasPendingWork)

  running = [tgProApp]
  h.hardware.failReleaseAll = true
  h.clock.advance(5)
  #expect(!apply(core, [FanTarget(fan: 0, rpm: 3100)]).ok)
  #expect(!core.isHoldingFans)
  #expect(h.marker.exists, "kept for a later retry")
  #expect(core.hasPendingWork, "the helper must not exit with the fans still manual")
  #expect(h.hardware.fans[0].mode == .manual)

  // The other program quit again; still failing: it keeps trying, and keeps the helper alive.
  running = []
  let tries = h.hardware.releaseCount
  h.clock.advance(core.config.wakeCheckRetry + 0.5)
  core.tick()
  #expect(h.hardware.releaseCount == tries + 1)
  #expect(core.hasPendingWork)

  h.hardware.failReleaseAll = false
  h.clock.advance(core.config.wakeCheckRetry + 0.5)
  core.tick()
  #expect(h.hardware.fans.allSatisfy { $0.mode == .system })
  #expect(!h.marker.exists)
  #expect(!core.hasPendingWork)
}

@Test func aPendingCleanupGivesUpWhenAnotherProgramHasTheFansByNow() {
  var running: [ConflictingProcess] = []
  let h = Harness()
  let core = HelperCore(hardware: h.hardware, marker: h.marker, conflicts: { running }, now: { h.clock.now })
  #expect(apply(core, [FanTarget(fan: 0, rpm: 3000)]).ok)
  h.hardware.failReleaseAll = true
  running = [tgProApp]
  h.clock.advance(5)
  _ = apply(core, [FanTarget(fan: 0, rpm: 3100)])
  #expect(core.hasPendingWork)
  #expect(h.marker.exists)

  // TG Pro is running and steering the fans: releasing again would take them from it.
  let tries = h.hardware.releaseCount
  h.hardware.failReleaseAll = false
  h.clock.advance(core.config.wakeCheckRetry + 0.5)
  core.tick()
  #expect(h.hardware.releaseCount == tries, "left alone")
  #expect(!h.marker.exists, "nothing of ours left to recover")
  #expect(!core.hasPendingWork)

  // Only a known program's leftover component: still cleaned up as before.
  let h2 = Harness()
  var leftovers: [ConflictingProcess] = []
  let core2 = HelperCore(hardware: h2.hardware, marker: h2.marker, conflicts: { leftovers }, now: { h2.clock.now })
  #expect(apply(core2, [FanTarget(fan: 0, rpm: 3000)]).ok)
  h2.hardware.failReleaseAll = true
  h2.clock.advance(61)
  core2.tick()
  leftovers = [mfcHelper]
  h2.hardware.failReleaseAll = false
  h2.clock.advance(core2.config.wakeCheckRetry + 0.5)
  core2.tick()
  #expect(h2.hardware.fans.allSatisfy { $0.mode == .system })
}

@Test func aMarkerFromAPreviousRunIsNotActedOnWhileAnotherProgramIsRunning() {
  var h = Harness()
  h.conflicts = [tgProApp]
  h.marker.write(Lease(client: "agent", targets: [], acquiredAt: h.clock.now, expiresAt: h.clock.now))
  h.hardware.set(0, mode: .manual)
  let core = h.makeCore()
  core.start()
  #expect(h.hardware.releaseCount == 0)
  #expect(!h.marker.exists)

  var h2 = Harness()
  h2.conflicts = [mfcHelper]
  h2.marker.write(Lease(client: "agent", targets: [], acquiredAt: h2.clock.now, expiresAt: h2.clock.now))
  h2.hardware.set(0, mode: .manual)
  h2.makeCore().start()
  #expect(h2.hardware.releaseCount == 1, "a leftover component isn't steering anything")
}

@Test func anotherProgramWritingTheTargetsEndsOurLeaseAndKeepsTheClientOutForAWhile() {
  let h = Harness()
  let core = h.makeCore()
  #expect(core.handle(HelperRequest(op: .apply, targets: [FanTarget(fan: 0, rpm: 3000)], ttlSeconds: 15, client: Identity.agentClient)).ok)

  // During the unlock period and right after our own write, targets aren't looked at.
  h.hardware.fans[0] = FanState(index: 0, actualRPM: 3000, targetRPM: 4200, minRPM: 1350, maxRPM: 5349, mode: .manual, modeRaw: 1)
  h.clock.advance(1)
  core.tick()
  #expect(core.isHoldingFans)
  // Renewals with the same targets (every 5 s, like the agent) don't write them again and keep the lease alive.
  for _ in 0..<2 {
    h.clock.advance(5)
    #expect(core.handle(HelperRequest(op: .apply, targets: [FanTarget(fan: 0, rpm: 3000)], ttlSeconds: 15, client: Identity.agentClient)).ok)
    core.tick()
    #expect(core.isHoldingFans)
  }
  // Past the unlock period from here on.
  h.clock.advance(4)
  #expect(core.handle(HelperRequest(op: .apply, targets: [FanTarget(fan: 0, rpm: 3000)], ttlSeconds: 15, client: Identity.agentClient)).ok)
  #expect(h.hardware.fans[0].targetRPM == 4200, "a same-target renewal leaves the keys alone")

  // Three checks in a row with the target somewhere else.
  for _ in 0..<2 {
    h.clock.advance(1.1)
    core.tick()
    #expect(core.isHoldingFans)
  }
  h.clock.advance(1.1)
  core.tick()
  #expect(!core.isHoldingFans)
  #expect(core.lastRelease?.reason == .reclaimed)
  #expect(core.lastRelease?.detail?.contains("another program is writing fan speeds") == true)
  #expect(h.hardware.fans.allSatisfy { $0.mode == .system })

  // The agent is turned away for a minute (it waits, like after a conflict), others aren't.
  let refused = core.handle(HelperRequest(op: .apply, targets: [FanTarget(fan: 0, rpm: 3000)], ttlSeconds: 15, client: Identity.agentClient))
  #expect(!refused.ok)
  #expect(refused.cooldownUntil == nil, "not a thermal protection")
  #expect(core.handle(HelperRequest(op: .apply, targets: [FanTarget(fan: 0, rpm: 3000)], ttlSeconds: 15, client: "cli")).ok)
  _ = core.handle(HelperRequest(op: .release, client: "cli"))
  h.clock.advance(core.config.rewriteHoldOff + 1)
  #expect(core.handle(HelperRequest(op: .apply, targets: [FanTarget(fan: 0, rpm: 3000)], ttlSeconds: 15, client: Identity.agentClient)).ok)
}

@Test func smallDeviationsAndOurOwnRewritesAreNotAnotherProgram() {
  let h = Harness()
  let core = h.makeCore()
  let agent = { (rpm: Double) in
    core.handle(HelperRequest(op: .apply, targets: [FanTarget(fan: 0, rpm: rpm)], ttlSeconds: 15, client: Identity.agentClient))
  }
  #expect(agent(3000).ok)
  // Within the tolerance: ignored for as long as it likes.
  h.hardware.fans[0] = FanState(index: 0, actualRPM: 3000, targetRPM: 3100, minRPM: 1350, maxRPM: 5349, mode: .manual, modeRaw: 1)
  for _ in 0..<10 {
    h.clock.advance(1.1)
    core.tick()
    if core.lease == nil { break }
    _ = agent(3000)
  }
  #expect(core.isHoldingFans)

  // A mismatch that goes away (it was a read in the middle of our own write) restarts the count.
  h.hardware.fans[0] = FanState(index: 0, actualRPM: 3000, targetRPM: 4500, minRPM: 1350, maxRPM: 5349, mode: .manual, modeRaw: 1)
  h.clock.advance(3)
  core.tick()
  h.clock.advance(1.1)
  core.tick()
  h.hardware.fans[0] = FanState(index: 0, actualRPM: 3000, targetRPM: 3000, minRPM: 1350, maxRPM: 5349, mode: .manual, modeRaw: 1)
  h.clock.advance(1.1)
  core.tick()
  h.hardware.fans[0] = FanState(index: 0, actualRPM: 3000, targetRPM: 4500, minRPM: 1350, maxRPM: 5349, mode: .manual, modeRaw: 1)
  h.clock.advance(1.1)
  core.tick()
  h.clock.advance(1.1)
  core.tick()
  #expect(core.isHoldingFans, "two bad checks, a good one, two bad checks: not three in a row")
}

@Test func anyFailedReleaseGetsRetriedNotJustTheOneAfterWaking() {
  let h = Harness()
  let core = h.makeCore()
  #expect(apply(core, [FanTarget(fan: 0, rpm: 3000)], ttl: 10).ok)
  h.hardware.failReleaseAll = true
  h.clock.advance(11)
  core.tick()
  #expect(core.lastRelease?.reason == .expired)
  #expect(core.hasPendingWork)
  h.hardware.failReleaseAll = false
  h.clock.advance(core.config.wakeCheckRetry + 0.5)
  core.tick()
  #expect(h.hardware.fans.allSatisfy { $0.mode == .system })
  #expect(!core.hasPendingWork)
}

@Test func aConflictDoesNotEndSomeoneElsesLease() {
  var running: [ConflictingProcess] = []
  let h = Harness()
  let core = HelperCore(hardware: h.hardware, marker: h.marker, conflicts: { running }, now: { h.clock.now })
  #expect(core.handle(HelperRequest(op: .apply, targets: [FanTarget(fan: 0, rpm: 5000)], ttlSeconds: 600, client: "cli")).ok)
  running = [tgProApp]
  let refused = apply(core, [FanTarget(fan: 0, rpm: 3000)])
  #expect(!refused.ok)
  #expect(core.isHoldingFans, "the agent's refused request leaves the manual setting alone")
}

@Test func aBackgroundComponentAloneNeverBlocksAnApply() {
  // The helper's scan only returns main apps, so with just the component running the list is empty.
  let h = Harness()
  let core = h.makeCore()
  #expect(apply(core, [FanTarget(fan: 0, rpm: 3000)]).ok)
}

@Test func fanModeMapsMeasuredValues() {
  #expect(FanMode(raw: 1) == .manual)
  #expect(FanMode(raw: 3) == .system)
  #expect(FanMode(raw: 0) == .system)
  #expect(FanMode(raw: 7) == .other(7))
}

@Test func manualOverrideWinsOverAgent() {
  let h = Harness()
  let core = h.makeCore()
  let agent = { (rpm: Double) in
    core.handle(HelperRequest(op: .apply, targets: [FanTarget(fan: 0, rpm: rpm)], ttlSeconds: 15, client: Identity.agentClient))
  }

  #expect(agent(2000).ok)
  #expect(apply(core, [FanTarget(fan: 0, rpm: 4000)]).ok, "a manual set replaces the agent's lease")
  #expect(!agent(2000).ok, "the agent can't take it back")
  _ = core.handle(HelperRequest(op: .release, client: Identity.agentClient))
  #expect(core.lease?.client == "test", "the agent can't release someone else's lease")

  _ = core.handle(HelperRequest(op: .release, client: "test"))
  #expect(agent(2000).ok, "after the override ends the agent may hold again")
}

@Test func sleepWithoutLeaseTouchesNothing() {
  let h = Harness()
  let core = h.makeCore()
  core.willSleep()
  #expect(h.hardware.releaseCount == 0)
  #expect(core.lastRelease == nil)
}

@Test func sleepReleasesEvenWhenTheHardwareRefusesAndKeepsTheMarker() {
  let h = Harness()
  let core = h.makeCore()
  _ = apply(core, [FanTarget(fan: 0, rpm: 3000)])
  h.hardware.failReleaseAll = true
  core.willSleep()

  #expect(!core.isHoldingFans, "the lease is gone either way, so sleep is never held up")
  #expect(core.lastRelease?.reason == .sleep)
  #expect(h.marker.exists, "the next helper start retries the release")
}

@Test func wakeHandsBackFansLeftInManualModeWithoutLease() {
  let h = Harness()
  let core = h.makeCore()
  _ = apply(core, [FanTarget(fan: 0, rpm: 3000)])
  h.hardware.failReleaseAll = true
  core.willSleep()
  h.hardware.failReleaseAll = false
  h.hardware.set(0, mode: .manual)  // the failed release left it behind
  let releases = h.hardware.releaseCount

  core.didWake()
  core.tick()
  #expect(h.hardware.releaseCount == releases, "readings need a moment after waking")
  h.clock.advance(core.config.wakeCheckDelay + 0.5)
  core.tick()

  #expect(h.hardware.releaseCount == releases + 1)
  #expect(h.hardware.fans.allSatisfy { $0.mode == .system })
  #expect(core.lastRelease?.reason == .recovered)
  #expect(!h.marker.exists)
}

@Test func wakeLeavesManualFansAloneWhenAnotherFanProgramIsRunning() {
  var h = Harness()
  h.conflicts = [tgProApp]
  h.hardware.set(0, mode: .manual)
  let core = h.makeCore()

  core.didWake()
  h.clock.advance(core.config.wakeCheckDelay + 0.5)
  core.tick()
  #expect(h.hardware.releaseCount == 0)
  #expect(h.hardware.fans[0].mode == .manual)
}

@Test func wakeDoesNotTouchFansThatAreInSystemModeOrHeldByALease() {
  let h = Harness()
  let core = h.makeCore()
  core.didWake()
  h.clock.advance(core.config.wakeCheckDelay + 0.5)
  core.tick()
  #expect(h.hardware.releaseCount == 0)

  // The agent re-took the fans before the check ran: that lease is legitimate.
  core.didWake()
  _ = apply(core, [FanTarget(fan: 0, rpm: 3000)])
  h.clock.advance(core.config.wakeCheckDelay + 0.5)
  core.tick()
  #expect(core.isHoldingFans)
  #expect(h.hardware.releaseCount == 0)
}

@Test func powerMessagesAreMappedAndSleepRequestsAlwaysNeedAnAnswer() {
  #expect(PowerMessage(raw: 0xE000_0270) == .canSleep)
  #expect(PowerMessage(raw: 0xE000_0280) == .willSleep)
  #expect(PowerMessage(raw: 0xE000_0300) == .didWake)
  #expect(PowerMessage(raw: 0xE000_0320) == nil)
  #expect(PowerMessage.canSleep.needsAcknowledgement)
  #expect(PowerMessage.willSleep.needsAcknowledgement)
  #expect(!PowerMessage.didWake.needsAcknowledgement)
}

@Test func wakeCleanupRetriesWhenTheReleaseFailsAndKeepsTheHelperAlive() {
  let h = Harness()
  let core = h.makeCore()
  h.hardware.set(0, mode: .manual)
  h.marker.stored = Lease(client: "agent", targets: [], acquiredAt: h.clock.now, expiresAt: h.clock.now)
  h.hardware.failReleaseAll = true

  core.didWake()
  #expect(core.hasPendingWork)
  h.clock.advance(core.config.wakeCheckDelay + 0.5)
  core.tick()
  #expect(h.hardware.releaseCount == 1)
  #expect(core.hasPendingWork, "failed: the helper must not idle out with fans left in manual mode")

  core.tick()
  #expect(h.hardware.releaseCount == 1, "not again within the same second")
  h.clock.advance(core.config.wakeCheckRetry + 0.5)
  h.hardware.failReleaseAll = false
  core.tick()
  #expect(h.hardware.releaseCount == 2)
  #expect(h.hardware.fans.allSatisfy { $0.mode == .system })
  #expect(!core.hasPendingWork)
  #expect(!h.marker.exists)
}

@Test func wakeCleanupRetriesWhenTheFansCannotBeRead() {
  let h = Harness()
  let core = h.makeCore()
  h.hardware.set(1, mode: .manual)
  h.hardware.failReadFans = true

  core.didWake()
  h.clock.advance(core.config.wakeCheckDelay + 0.5)
  core.tick()
  #expect(core.hasPendingWork)
  #expect(h.hardware.releaseCount == 0)

  h.hardware.failReadFans = false
  h.clock.advance(core.config.wakeCheckRetry + 0.5)
  core.tick()
  #expect(h.hardware.releaseCount == 1)
  #expect(!core.hasPendingWork)
}

@Test func wakeCleanupSlowsDownAfterTheLimitButNeverGivesUp() {
  let h = Harness()
  let core = h.makeCore()
  h.hardware.set(0, mode: .manual)
  h.hardware.failReleaseAll = true
  core.didWake()
  h.clock.advance(core.config.wakeCheckDelay + 0.5)
  while h.clock.now < Date(timeIntervalSince1970: 1_000_000 + core.config.wakeCheckLimit + 10) {
    core.tick()
    h.clock.advance(1)
  }
  #expect(core.hasPendingWork, "still trying after the limit: the helper must not exit")

  // Slow rate: a tick a few seconds later does nothing, one after the slow interval retries.
  core.tick()
  let attempts = h.hardware.releaseCount
  h.clock.advance(core.config.wakeCheckRetry + 1)
  core.tick()
  #expect(h.hardware.releaseCount == attempts)
  h.clock.advance(core.config.wakeCheckSlowRetry)
  h.hardware.failReleaseAll = false
  core.tick()
  #expect(h.hardware.releaseCount == attempts + 1)
  #expect(!core.hasPendingWork)
  #expect(h.hardware.fans.allSatisfy { $0.mode == .system })
}

@Test func wakeCleanupRetriesWhileAFanModeIsUnreadable() {
  let h = Harness()
  let core = h.makeCore()
  h.hardware.set(0, mode: .manual)
  let old = h.hardware.fans[1]
  h.hardware.fans[1] = FanState(
    index: 1, actualRPM: old.actualRPM, targetRPM: old.targetRPM, minRPM: old.minRPM, maxRPM: old.maxRPM,
    mode: nil, modeRaw: nil)

  core.didWake()
  h.clock.advance(core.config.wakeCheckDelay + 0.5)
  core.tick()
  #expect(core.hasPendingWork)
  #expect(h.hardware.releaseCount == 0, "can't tell yet what state the fans are in")

  h.hardware.set(1, mode: .system)
  h.clock.advance(core.config.wakeCheckRetry + 0.5)
  core.tick()
  #expect(h.hardware.releaseCount == 1)
  #expect(!core.hasPendingWork)
}

@Test func wakeCleanupEndsWhenThereIsNothingToDo() {
  let h = Harness()
  let core = h.makeCore()
  core.didWake()
  #expect(core.hasPendingWork)
  h.clock.advance(core.config.wakeCheckDelay + 0.5)
  core.tick()
  #expect(!core.hasPendingWork)
}

@Test func repeatedReleaseRetriesAfterAFailedReleaseAndReportsTheResult() {
  let h = Harness()
  let core = h.makeCore()
  _ = apply(core, [FanTarget(fan: 0, rpm: 3000)])
  h.hardware.failReleaseAll = true
  let first = core.handle(HelperRequest(op: .release, client: "test"))
  #expect(first.lease == nil)
  #expect(h.marker.exists)

  let second = core.handle(HelperRequest(op: .release, client: "test"))
  #expect(!second.ok, "still failing, and it says so")
  #expect(second.error?.contains("Release failed") == true)
  #expect(h.hardware.releaseCount == 2)

  h.hardware.failReleaseAll = false
  let third = core.handle(HelperRequest(op: .release, client: "test"))
  #expect(third.ok)
  #expect(!h.marker.exists)
  #expect(h.hardware.fans.allSatisfy { $0.mode == .system })
}

@Test func releaseWithNothingToUndoReturnsAtOnce() {
  let h = Harness()
  let core = h.makeCore()
  let response = core.handle(HelperRequest(op: .release, client: "test"))
  #expect(response.ok)
  #expect(h.hardware.releaseCount == 0)
}

@Test func releaseClearsStrayManualFansButNotAnotherPrograms() {
  var h = Harness()
  h.hardware.set(0, mode: .manual)
  var core = h.makeCore()
  #expect(core.handle(HelperRequest(op: .release, client: "test")).ok)
  #expect(h.hardware.releaseCount == 1)
  #expect(h.hardware.fans[0].mode == .system)

  h.conflicts = [tgProApp]
  h.hardware.set(1, mode: .manual)
  core = h.makeCore()
  #expect(core.handle(HelperRequest(op: .release, client: "test")).ok)
  #expect(h.hardware.releaseCount == 1, "manual mode owned by another program is left alone")
}

// MARK: leftover manual fans (agent side)

private func fanStates(manual: Bool) -> [FanState] {
  let mode: FanMode = manual ? .manual : .system
  return [
    FanState(index: 0, actualRPM: 3000, targetRPM: 3000, minRPM: 1350, maxRPM: 5349, mode: mode, modeRaw: manual ? 1 : 3),
    FanState(index: 1, actualRPM: 3000, targetRPM: 3000, minRPM: 1458, maxRPM: 5777, mode: .system, modeRaw: 3),
  ]
}

@Test func leftoverManualFansAreHandedBackWhenOnlyAKnownComponentIsAround() {
  var cleanup = StrayFanCleanup()
  let t0 = Date(timeIntervalSince1970: 1_000_000)
  func check(_ at: TimeInterval, manual: Bool = true, holding: Bool = false, manualHold: Bool = false, own: Date? = nil,
             _ processes: [ConflictingProcess] = [mfcHelper]) -> String? {
    cleanup.check(now: t0.addingTimeInterval(at), fans: fanStates(manual: manual), holding: holding, manualHold: manualHold,
                  lastOwnRelease: own, processes: { processes })
  }
  #expect(check(0) == "Macs Fan Control")
  #expect(check(10) == nil, "rate limited")
  #expect(check(31) == "Macs Fan Control")
}

@Test func leftoverCleanupLeavesEverythingElseAlone() {
  let t0 = Date(timeIntervalSince1970: 1_000_000)
  func decide(manual: Bool = true, holding: Bool = false, manualHold: Bool = false, own: Date? = nil,
              _ processes: [ConflictingProcess]) -> String? {
    var cleanup = StrayFanCleanup()
    return cleanup.check(now: t0, fans: fanStates(manual: manual), holding: holding, manualHold: manualHold,
                         lastOwnRelease: own, processes: { processes })
  }
  #expect(decide([mfcHelper]) == "Macs Fan Control")
  #expect(decide(manual: false, [mfcHelper]) == nil, "fans are with the system")
  #expect(decide(holding: true, [mfcHelper]) == nil, "our own lease")
  #expect(decide(manualHold: true, [mfcHelper]) == nil, "someone's manual setting is in place")
  #expect(decide(own: t0.addingTimeInterval(-5), [mfcHelper]) == nil, "right after our own release the mode still reads manual")
  #expect(decide(own: t0.addingTimeInterval(-20), [mfcHelper]) == "Macs Fan Control")
  #expect(decide([tgProApp, mfcHelper]) == nil, "a running app may have set them")
  #expect(decide([strangeHelper]) == nil, "unknown component")
  #expect(decide([mfcHelper, strangeHelper]) == nil)
  #expect(decide([]) == nil, "nothing known is running: could be any program")
}

@Test func leftoverCleanupOnlyScansWhenItMightActAndTheHelperThenReleases() {
  var cleanup = StrayFanCleanup()
  var scans = 0
  let t0 = Date(timeIntervalSince1970: 1_000_000)
  _ = cleanup.check(now: t0, fans: fanStates(manual: false), holding: false, manualHold: false, lastOwnRelease: nil,
                    processes: { scans += 1; return [] })
  #expect(scans == 0, "fans are with the system: no process scan")

  // And the helper's side: with only the leftover component running, a plain release really clears them.
  var h = Harness()
  h.conflicts = [mfcHelper]
  h.hardware.set(0, mode: .manual)
  let core = h.makeCore()
  #expect(core.handle(HelperRequest(op: .release, client: Identity.agentClient)).ok)
  #expect(h.hardware.fans.allSatisfy { $0.mode == .system })
}

@Test func withTheSwitchOffTheAgentLooksAtTheFansOnlyEveryHalfMinute() {
  var cleanup = StrayFanCleanup()
  let t0 = Date(timeIntervalSince1970: 1_000_000)
  func look(_ at: TimeInterval) -> Bool { cleanup.shouldLookWhileOff(now: t0.addingTimeInterval(at)) }
  #expect(look(0))
  #expect(!look(1))
  #expect(!look(29))
  #expect(look(30))
  // The same decision as with the switch on.
  let name = cleanup.check(
    now: t0, fans: fanStates(manual: true), holding: false, manualHold: false, lastOwnRelease: nil,
    processes: { [mfcHelper] })
  #expect(name == "Macs Fan Control")
}

@Test func aFanStillRampingDoesNotHideAnotherProgramWritingTheOtherFan() {
  let h = Harness()
  let core = h.makeCore()
  func apply(_ rpm0: Double) {
    #expect(core.handle(HelperRequest(
      op: .apply, targets: [FanTarget(fan: 0, rpm: rpm0), FanTarget(fan: 1, rpm: 3000)], ttlSeconds: 15,
      client: Identity.agentClient)).ok)
  }
  apply(2000)
  // Past the unlock period, fan 0 keeps ramping every second while someone moves fan 1.
  var rpm = 2000.0
  for _ in 0..<16 {
    h.clock.advance(1)
    rpm += 100
    apply(rpm)
    core.tick()
  }
  #expect(core.isHoldingFans)
  let old = h.hardware.fans[1]
  h.hardware.fans[1] = FanState(
    index: 1, actualRPM: 4000, targetRPM: 4500, minRPM: old.minRPM, maxRPM: old.maxRPM, mode: .manual, modeRaw: 1)
  for _ in 0..<3 {
    h.clock.advance(1)
    rpm += 100
    apply(rpm)
    core.tick()
  }
  #expect(!core.isHoldingFans)
  #expect(core.lastRelease?.detail?.contains("fan 1") == true)
}

@Test func unlockingAgainDuringALeaseRestartsTheModeGrace() {
  let h = Harness()
  let core = h.makeCore()
  let request = HelperRequest(op: .apply, targets: [FanTarget(fan: 0, rpm: 3000)], ttlSeconds: 15, client: Identity.agentClient)
  #expect(core.handle(request).ok)
  for _ in 0..<4 {
    h.clock.advance(5)
    #expect(core.handle(request).ok)
    core.tick()
  }
  #expect(core.isHoldingFans)
  // Firmware takes fan 0 back between ticks; the next renewal unlocks it again. Mode reads still lag, which
  // mustn't count as losing it right away.
  h.hardware.fans[0] = FanState(index: 0, actualRPM: 0, targetRPM: 0, minRPM: 1350, maxRPM: 5349, mode: .system, modeRaw: 3)
  #expect(core.handle(request).ok)
  #expect(h.hardware.fans[0].targetRPM == 3000, "targets are written again after an unlock")
  h.hardware.fans[0] = FanState(index: 0, actualRPM: 0, targetRPM: 3000, minRPM: 1350, maxRPM: 5349, mode: .system, modeRaw: 3)
  h.clock.advance(1)
  core.tick()
  #expect(core.isHoldingFans)
}
