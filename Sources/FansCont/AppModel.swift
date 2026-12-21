import FanCore
import Foundation
import SwiftUI

/// State behind the status item and the popup.
///
/// Popup open: refresh every 2 s with a full read (SMC, helper, conflicts).
/// Popup closed: every 5 s, only config.json and state.json, enough to keep the icon honest. (With "在菜单栏显示温度"
/// on and no temperature from the agent, that read also takes one die reading.)
///
/// Every read also feeds `AlertTracker`; what it reports becomes a system notification while the popup is closed.
@MainActor
final class AppModel: ObservableObject {
  static let shared = AppModel()

  @Published private(set) var status: MenuStatus
  private(set) var isOpen = false
  /// The Settings window is showing: the rules chart wants the live temperature, so reads are as frequent as with the popup.
  private var settingsVisible = false

  private let source = StatusSource()
  private var input: StatusInput
  private var lastDetail: String?
  private var loop: Task<Void, Never>?
  /// Bumped by every user action, so a read that started before it can't put the old value back.
  private var generation = 0
  private var saveFailedReset: Task<Void, Never>?
  /// Set synchronously on the main actor before the work starts, so a double click does nothing.
  private var endingManual = false
  private var restartingServices = false
  private var startingFullSpeed = false
  /// The uninstall has started: nothing that touches the services, the helper or config.json may run any more.
  private(set) var isUninstalling = false
  private var alerts = AlertTracker()

  private static let openInterval: Duration = .seconds(2)
  private static let closedInterval: Duration = .seconds(5)

  private init() {
    let initial = StatusInput.fromFiles(suppressAgentNotice: true, canRestartServices: Services.runsFromApplications)
    input = initial
    status = MenuStatus.make(initial)
  }

  /// Launch-time registration of the helper, agent and login item, behind the uninstall's own queue.
  func registerServicesAtLaunch() {
    guard !isUninstalling else { return }
    source.registerAtLaunch()
  }

  func start() {
    guard loop == nil else { return }
    restartLoop()
  }

  func setOpen(_ open: Bool) {
    guard open != isOpen else { return }
    isOpen = open
    restartLoop()
  }

  func setSettingsVisible(_ visible: Bool) {
    guard visible != settingsVisible else { return }
    settingsVisible = visible
    restartLoop()
  }

  // MARK: reading

  private func restartLoop() {
    guard !isUninstalling else { return }
    loop?.cancel()
    loop = Task { [weak self] in
      while !Task.isCancelled {
        guard let self else { return }
        let full = self.isOpen || self.settingsVisible
        let started = self.generation
        let next = await self.source.read(full: full, wantsTemperature: Preferences.showsMenuBarTemperature)
        if Task.isCancelled { return }
        self.notify(next)
        if started == self.generation { self.apply(next, full: full) }
        let interval = full ? Self.openInterval : Self.closedInterval
        try? await Task.sleep(for: interval)
      }
    }
  }

  /// Alerts are tracked on every read, so one that happened with the popup open isn't announced when it closes;
  /// the popup showed it already.
  private func notify(_ read: StatusInput) {
    let state = read.agentRunning ? read.state : nil
    let found = alerts.update(state: state, now: read.now)
    guard !isOpen, Preferences.notifiesOnProblems else { return }
    for alert in found {
      Notifier.shared.post(alert, now: read.now)
    }
  }

  private func apply(_ read: StatusInput, full: Bool) {
    var next = read
    next.saveFailed = input.saveFailed
    input = next
    var made = MenuStatus.make(next)
    if full {
      lastDetail = made.detail
    } else if made.detail == nil, let lastDetail {
      // Closed reads carry no live numbers; keep the last ones so the popup doesn't jump when it opens.
      made = made.replacingDetail(lastDetail)
    }
    if made != status { status = made }
  }

  /// A setting that changes what the closed popup reads (the menu bar number) took effect: read again now.
  func preferencesChanged() {
    guard loop != nil else { return }
    restartLoop()
  }

  /// Runs the uninstall. From here on every action above does nothing, the polling stops, and the steps
  /// are queued on the source's own queue, behind any work already waiting there.
  func uninstall() async -> Uninstall.Report {
    isUninstalling = true
    loop?.cancel()
    loop = nil
    return await source.uninstall()
  }

  // MARK: actions

  func setBias(_ value: Double) {
    guard !isUninstalling else { return }
    let bias = BiasScale.snap(value)
    guard bias != BiasScale.snap(input.bias) else { return }
    var config = AgentConfig.load()
    config.bias = bias
    guard save(config) else { return }
    input.bias = bias
    generation += 1
    refreshStatus()
  }

  func setAuto(_ on: Bool) {
    guard !isUninstalling, on != input.auto else { return }
    var config = AgentConfig.load()
    config.auto = on
    guard save(config) else { return }
    input.auto = on
    generation += 1
    refreshStatus()
    if !on {
      Task {
        await source.releaseFans()
        restartLoop()
      }
    }
  }

  /// "结束手动设置": hand the fans back now. Leaves the automatic-control switch alone, so the agent
  /// takes over again if it is on, and macOS does if it is off.
  func endManual() {
    guard !isUninstalling, !endingManual else { return }
    endingManual = true
    Task {
      await source.releaseFans()
      endingManual = false
      restartLoop()
    }
  }

  /// "全速运行 30 分钟". A refusal needs no message of its own: the next read shows why (protection, another
  /// fan program, the services), and the row disappears.
  func startFullSpeed() {
    guard !isUninstalling, !startingFullSpeed else { return }
    startingFullSpeed = true
    Task {
      _ = await source.startFullSpeed()
      startingFullSpeed = false
      generation += 1
      restartLoop()
    }
  }

  /// Settings: "用电池时更安静". Keeps auto and bias as they are in the file. False if the file can't be written.
  func setQuieterOnBattery(_ on: Bool) -> Bool {
    guard !isUninstalling else { return false }
    var config = AgentConfig.load()
    guard config.quieterOnBattery != on else { return true }
    config.quieterOnBattery = on
    do {
      try config.save()
      return true
    } catch {
      return false
    }
  }

  /// Settings: "智能 / 自定义规则". The first switch to rules starts from "均衡". False if the file can't be written.
  func setAdjustMode(_ mode: AdjustMode) -> Bool {
    guard !isUninstalling else { return false }
    let current = AgentConfig.load()
    let next = current.switching(to: mode)
    if next != current {
      do { try next.save() } catch { return false }
    }
    input.mode = next.mode
    generation += 1
    refreshStatus()
    return true
  }

  /// Settings: the edited steps, which are then in use. False if the file can't be written.
  func setRules(_ rules: [FanRule]) -> Bool {
    guard !isUninstalling, let next = AgentConfig.load().settingRules(rules) else { return false }
    do { try next.save() } catch { return false }
    input.mode = .rules
    generation += 1
    refreshStatus()
    return true
  }

  /// "试听 5 秒". False if the helper refused or couldn't be reached; the next read shows why in the popup.
  func startPreview(percent: Int) async -> Date? {
    guard !isUninstalling else { return nil }
    let started = await source.startPreview(percent: percent)
    generation += 1
    restartLoop()
    return started
  }

  func stopPreview() {
    guard !isUninstalling else { return }
    Task {
      await source.stopPreview()
      restartLoop()
    }
  }

  /// "重新启动": re-register the background services and restart the agent.
  func restartServices() {
    guard !isUninstalling, !restartingServices else { return }
    restartingServices = true
    Task {
      await source.restartServices()
      restartingServices = false
      restartLoop()
    }
  }

  /// Writes config.json. A failure leaves everything as it was and shows a short notice.
  private func save(_ config: AgentConfig) -> Bool {
    do {
      try config.save()
      setSaveFailed(false)
      return true
    } catch {
      setSaveFailed(true)
      return false
    }
  }

  private func setSaveFailed(_ failed: Bool) {
    saveFailedReset?.cancel()
    input.saveFailed = failed
    refreshStatus()
    guard failed else { return }
    saveFailedReset = Task {
      try? await Task.sleep(for: .seconds(6))
      if Task.isCancelled { return }
      input.saveFailed = false
      refreshStatus()
    }
  }

  private func refreshStatus() {
    let made = MenuStatus.make(input)
    status = made.detail == nil ? made.replacingDetail(lastDetail) : made
  }
}
