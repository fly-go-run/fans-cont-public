import AppKit
import Combine
import FanCore
import ServiceManagement
import SwiftUI

/// State and actions behind the Settings window.
///
/// Where each setting lives: "登录时打开" is SMAppService's own state, the menu bar number and notifications are
/// UserDefaults, and the adjust mode, the custom steps and "用电池时更安静" are config.json (the agent reads it).
@MainActor
final class SettingsModel: ObservableObject {
  enum LoginItem: Equatable {
    /// Not running from /Applications, where registering wouldn't mean anything.
    case hidden
    case off
    case on
    /// Registered, but the user has yet to allow it in System Settings.
    case needsApproval
  }

  @Published private(set) var loginItem: LoginItem = .hidden
  @Published private(set) var showsTemperature = Preferences.showMenuBarTemperatureDefault
  @Published private(set) var quieterOnBattery = true
  @Published private(set) var notifies = Preferences.notifyOnProblemsDefault
  @Published private(set) var notificationsDenied = false
  /// The last write to config.json failed.
  @Published private(set) var saveFailed = false
  @Published private(set) var uninstalling = false

  /// What the chart marks as "now": the smoothed temperature, and the speed the agent is running (nil = macOS).
  struct Now: Equatable {
    var temperature: Double?
    var rulePercent: Int?
  }

  @Published private(set) var mode: AdjustMode = .smart
  /// The steps as shown: during a drag they are ahead of the file, which is written on release.
  @Published private(set) var rules = RulePresets.balanced.rules
  @Published private(set) var selection: Int?
  @Published private(set) var reading = Now()
  /// Seconds left of a running preview (nil = none).
  @Published private(set) var previewRemaining: Int?
  /// FansCont can move the fans and nothing manual holds them (same condition as "全速运行 30 分钟").
  @Published private(set) var canPreview = false
  /// Screenshots only: a given hover or drag state of the chart.
  let chartFixture: RuleChartState?
  /// A given typed-numbers popover for screenshots.
  let preciseFixture: (index: Int, temperature: String, percent: String)?
  private var previewTask: Task<Void, Never>?
  private var statusSubscription: AnyCancellable?

  let canUninstall: Bool
  let version: String?
  /// "用电池时更安静" only means something on a Mac with an internal battery.
  let hasBattery: Bool
  /// Screenshots only: nothing is read or written.
  private let isPreview: Bool
  private var saveFailedReset: Task<Void, Never>?

  init() {
    canUninstall = Services.runsFromApplications
    version = Self.bundleVersion
    hasBattery = IOKitPowerSource.hasInternalBattery
    isPreview = false
    chartFixture = nil
    preciseFixture = nil
    statusSubscription = AppModel.shared.$status.sink { [weak self] status in
      self?.statusChanged(status)
    }
    // The model lives as long as the app. Back from System Settings, the login item or the notification
    // permission may have changed.
    NotificationCenter.default.addObserver(
      forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
    ) { [weak self] _ in
      Task { @MainActor in self?.refresh() }
    }
  }

  /// Fixed values for the `render` command.
  init(
    loginItem: LoginItem, showsTemperature: Bool = false, quieterOnBattery: Bool = true, notifies: Bool = true,
    notificationsDenied: Bool = false, saveFailed: Bool = false, canUninstall: Bool = true,
    version: String? = "0.1.0 (202610051200)", hasBattery: Bool = true, mode: AdjustMode = .smart,
    rules: [FanRule] = RulePresets.balanced.rules, selection: Int? = nil, reading: Now = Now(),
    previewRemaining: Int? = nil, canPreview: Bool = false, chartFixture: RuleChartState? = nil,
    preciseFixture: (index: Int, temperature: String, percent: String)? = nil
  ) {
    self.mode = mode
    self.rules = rules
    self.selection = selection
    self.reading = reading
    self.previewRemaining = previewRemaining
    self.canPreview = canPreview
    self.chartFixture = chartFixture
    self.preciseFixture = preciseFixture
    self.hasBattery = hasBattery
    self.loginItem = loginItem
    self.showsTemperature = showsTemperature
    self.quieterOnBattery = quieterOnBattery
    self.notifies = notifies
    self.notificationsDenied = notificationsDenied
    self.saveFailed = saveFailed
    self.canUninstall = canUninstall
    self.version = version
    isPreview = true
  }

  /// "0.1.0 (202610051200)", or nil when not running from a built app.
  private static var bundleVersion: String? {
    guard let short = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String else {
      return nil
    }
    guard let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String else { return short }
    return "\(short) (\(build))"
  }

  // MARK: reading

  func refresh() {
    guard !isPreview else { return }
    loginItem = Self.currentLoginItem()
    showsTemperature = Preferences.showsMenuBarTemperature
    notifies = Preferences.notifiesOnProblems
    let config = AgentConfig.load()
    quieterOnBattery = config.quieterOnBattery
    mode = config.mode
    rules = config.rules ?? RulePresets.balanced.rules
    Task {
      notificationsDenied = await Notifier.shared.isDenied()
    }
  }

  private func statusChanged(_ status: MenuStatus) {
    let next = Now(temperature: status.menuBarTemperature, rulePercent: status.activeRule?.percent)
    if next != reading { reading = next }
    let can = status.allowsPreview && !AppModel.shared.isUninstalling
    if can != canPreview { canPreview = can }
  }

  /// What the "now" marker says. While a preview runs the fans are at the previewed step's speed, whatever the agent
  /// reports (it waits for the preview to end).
  var markerReading: Now {
    guard previewRemaining != nil, let selection, rules.indices.contains(selection) else { return reading }
    return Now(temperature: reading.temperature, rulePercent: rules[selection].percent)
  }

  /// The preview button shows when a step is selected and previewing is possible (or under way: it then cancels).
  var showsPreview: Bool {
    selection != nil && (canPreview || previewRemaining != nil)
  }

  private static func currentLoginItem() -> LoginItem {
    guard Services.runsFromApplications else { return .hidden }
    switch Services.loginItem.status {
    case .enabled: return .on
    case .requiresApproval: return .needsApproval
    default: return .off
    }
  }

  // MARK: changes

  func setLoginItem(_ on: Bool) {
    guard !isPreview, !AppModel.shared.isUninstalling else { return }
    do {
      try Services.setLoginItem(on)
    } catch {
      // The switch snaps back to whatever the system says.
    }
    loginItem = Self.currentLoginItem()
  }

  func setShowsTemperature(_ on: Bool) {
    guard !isPreview else { return }
    UserDefaults.standard.set(on, forKey: Preferences.showMenuBarTemperature)
    showsTemperature = on
    AppModel.shared.preferencesChanged()
  }

  func setQuieterOnBattery(_ on: Bool) {
    guard !isPreview else { return }
    saveFailedReset?.cancel()
    if AppModel.shared.setQuieterOnBattery(on) {
      quieterOnBattery = on
      saveFailed = false
      return
    }
    // Unchanged on screen, with a short note, like the popup's failed save.
    quieterOnBattery = AgentConfig.load().quieterOnBattery
    saveFailed = true
    saveFailedReset = Task {
      try? await Task.sleep(for: .seconds(6))
      if !Task.isCancelled { saveFailed = false }
    }
  }

  // MARK: adjust mode and steps

  func setMode(_ next: AdjustMode) {
    guard !isPreview, next != mode else { return }
    stopPreview()
    selection = nil
    if AppModel.shared.setAdjustMode(next) {
      let config = AgentConfig.load()
      mode = config.mode
      rules = config.rules ?? rules
      clearSaveFailed()
    } else {
      showSaveFailed()
    }
  }

  /// A drag is under way: only the screen follows.
  func liveRulesChanged(_ next: [FanRule]) {
    stopPreview()
    rules = next
  }

  /// A change is done: write it. On failure the steps go back to what the file says.
  func commitRules(_ next: [FanRule]) {
    guard !isPreview else { return }
    stopPreview()
    if AppModel.shared.setRules(next) {
      rules = next
      mode = .rules
      clearSaveFailed()
    } else {
      rules = AgentConfig.load().rules ?? RulePresets.balanced.rules
      showSaveFailed()
    }
  }

  func selectStep(_ index: Int?) {
    guard index != selection else { return }
    stopPreview()
    selection = index
  }

  func applyPreset(_ preset: RulePreset) {
    selection = nil
    commitRules(preset.rules)
  }

  private func clearSaveFailed() {
    saveFailedReset?.cancel()
    saveFailed = false
  }

  private func showSaveFailed() {
    saveFailedReset?.cancel()
    saveFailed = true
    saveFailedReset = Task {
      try? await Task.sleep(for: .seconds(6))
      if !Task.isCancelled { saveFailed = false }
    }
  }

  // MARK: preview

  func togglePreview() {
    if previewRemaining != nil { stopPreview() } else { startPreview() }
  }

  /// "试听 5 秒": the selected step's speed on all fans for five seconds, counted down on the button.
  func startPreview() {
    guard !isPreview, previewRemaining == nil, canPreview, let index = selection, rules.indices.contains(index) else { return }
    let percent = rules[index].percent
    let seconds = Int(RulePreview.duration)
    previewRemaining = seconds
    previewTask = Task { [weak self] in
      let started = await AppModel.shared.startPreview(percent: percent)
      guard let self, !Task.isCancelled else { return }
      // The countdown follows the helper's lease, which starts when the fans are really taken.
      guard let end = started else {
        self.previewRemaining = nil
        return
      }
      while !Task.isCancelled {
        let left = Int(end.timeIntervalSinceNow.rounded(.up))
        if left <= 0 {
          self.previewRemaining = nil
          self.previewTask = nil
          return
        }
        if left != self.previewRemaining { self.previewRemaining = left }
        try? await Task.sleep(for: .milliseconds(250))
      }
    }
  }

  func stopPreview() {
    guard previewRemaining != nil else { return }
    previewTask?.cancel()
    previewTask = nil
    previewRemaining = nil
    guard !isPreview else { return }
    AppModel.shared.stopPreview()
  }

  /// The window went away.
  func windowClosed() {
    stopPreview()
    selection = nil
  }

  func setNotifies(_ on: Bool) {
    guard !isPreview else { return }
    UserDefaults.standard.set(on, forKey: Preferences.notifyOnProblems)
    notifies = on
    guard on else { return }
    Task {
      await Notifier.shared.requestAuthorizationIfNeeded()
      notificationsDenied = await Notifier.shared.isDenied()
    }
  }

  func openLoginItemsSettings() {
    SMAppService.openSystemSettingsLoginItems()
  }

  func openNotificationSettings() {
    let pane = "x-apple.systempreferences:com.apple.Notifications-Settings.extension"
    let url = Bundle.main.bundleIdentifier.flatMap { URL(string: pane + "?id=" + $0) } ?? URL(string: pane)
    if let url { NSWorkspace.shared.open(url) }
  }

  // MARK: uninstall

  /// Confirmation as a sheet on the Settings window, then the steps off the main thread, then a last message and quit.
  func confirmUninstall(in window: NSWindow?) {
    guard !isPreview, !uninstalling else { return }
    let alert = NSAlert()
    alert.messageText = Uninstall.confirmTitle
    alert.informativeText = Uninstall.confirmText
    // Cancel is the default button, so Return never uninstalls.
    alert.addButton(withTitle: "取消")
    let uninstall = alert.addButton(withTitle: "卸载")
    uninstall.hasDestructiveAction = true
    let handle: (NSApplication.ModalResponse) -> Void = { [weak self] response in
      if response == .alertSecondButtonReturn { self?.uninstall() }
    }
    if let window {
      alert.beginSheetModal(for: window, completionHandler: handle)
    } else {
      handle(alert.runModal())
    }
  }

  private func uninstall() {
    uninstalling = true
    Task {
      finishUninstall(await AppModel.shared.uninstall())
    }
  }

  private func finishUninstall(_ report: Uninstall.Report) {
    let alert = NSAlert()
    alert.messageText = Uninstall.finishedTitle(report)
    alert.informativeText = Uninstall.finishedText(report)
    alert.addButton(withTitle: "好")
    NSApp.activate(ignoringOtherApps: true)
    alert.runModal()
    NSApplication.shared.terminate(nil)
  }
}

/// The Settings window's content: a grouped form, one page, no tabs.
struct SettingsView: View {
  static let width: CGFloat = 420

  @ObservedObject var model: SettingsModel
  /// For the uninstall sheet. Nil in screenshots.
  var window: () -> NSWindow? = { nil }

  @Environment(\.drawnControls) private var drawnControls

  var body: some View {
    VStack(spacing: 0) {
      Form {
        Section("调节方式") {
          VStack(alignment: .leading, spacing: 8) {
            modePicker
            if model.mode == .rules {
              Text("升档立即生效；降档要等温度回落 3°C 并保持一会儿。")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
          }
          if model.mode == .rules { rulesEditor }
        }

        if model.loginItem != .hidden {
          Section {
            toggle("登录时打开", Binding(get: { model.loginItem != .off }, set: { model.setLoginItem($0) }))
            if model.loginItem == .needsApproval {
              hint("需要在系统设置中允许", button: "打开登录项设置") { model.openLoginItemsSettings() }
            }
          } footer: {
            // Said once, only when it is the thing the user just did.
            if model.loginItem == .off {
              Text("关闭后，登录时不显示菜单栏图标，风扇调节照常在后台运行")
            }
          }
        }

        Section {
          toggle("在菜单栏显示温度", Binding(get: { model.showsTemperature }, set: { model.setShowsTemperature($0) }))
          if model.hasBattery && model.mode == .smart {
            toggle("用电池时更安静", Binding(get: { model.quieterOnBattery }, set: { model.setQuieterOnBattery($0) }))
          }
          if model.saveFailed {
            Text("设置没能保存，请再试一次").font(.callout).foregroundStyle(.secondary)
          }
          toggle("过热保护或风扇异常时通知", Binding(get: { model.notifies }, set: { model.setNotifies($0) }))
          if model.notificationsDenied {
            hint("通知已在系统设置中关闭", button: "打开通知设置") { model.openNotificationSettings() }
          }
        }
      }
      .formStyle(.grouped)
      .scrollDisabled(true)

      bottomBar
    }
    .frame(width: Self.width)
  }

  // MARK: adjust mode

  private var modePicker: some View {
    let binding = Binding(get: { model.mode }, set: { model.setMode($0) })
    return Group {
      if drawnControls {
        DrawnSegmented(titles: ["智能", "自定义规则"], selected: model.mode == .smart ? 0 : 1)
      } else {
        Picker("调节方式", selection: binding) {
          Text("智能").tag(AdjustMode.smart)
          Text("自定义规则").tag(AdjustMode.rules)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
      }
    }
    .accessibilityLabel("调节方式")
  }

  /// The chart, the preset menu above it and the preview button below.
  private var rulesEditor: some View {
    VStack(spacing: 6) {
      // The preview button (only with a step selected) on the left, the preset menu on the right.
      HStack {
        if model.showsPreview { previewButton }
        Spacer()
        presetMenu
      }
      RuleChart(model: model)
        .frame(height: 190)
    }
    .padding(.vertical, 2)
  }

  private var presetMenu: some View {
    let title = "预设：" + RuleChartText.presetTitle(for: model.rules)
    return Group {
      if drawnControls {
        HStack(spacing: 4) {
          Text(title)
          Image(systemName: "chevron.up.chevron.down").font(.system(size: 8, weight: .semibold))
        }
        .font(.callout)
        .foregroundStyle(.secondary)
      } else {
        Menu {
          ForEach(RulePresets.all, id: \.name) { preset in
            Button(preset.name) { model.applyPreset(preset) }
          }
        } label: {
          Text(title)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
      }
    }
    .accessibilityElement(children: .combine)
    .accessibilityLabel("从预设开始")
    .accessibilityValue(RuleChartText.presetTitle(for: model.rules))
  }

  private var previewButton: some View {
    let title = RuleChartText.previewTitle(remaining: model.previewRemaining)
    return Group {
      if drawnControls {
        Text(title).font(.callout).foregroundStyle(Color.accentColor)
      } else {
        Button(title) { model.togglePreview() }
          .buttonStyle(.borderless)
          .font(.callout)
          .foregroundStyle(Color.accentColor)
          .monospacedDigit()
      }
    }
    .accessibilityHint(model.previewRemaining == nil ? "把所有风扇开到这一档的转速" : "再点一次取消")
  }

  private var bottomBar: some View {
    HStack {
      if let version = model.version {
        Text("版本 \(version)").font(.footnote).foregroundStyle(.secondary)
      }
      Spacer()
      if model.canUninstall {
        if model.uninstalling {
          Text("正在卸载…").font(.callout).foregroundStyle(.secondary)
        } else {
          Button("卸载 FansCont…") { model.confirmUninstall(in: window()) }
        }
      }
    }
    .padding(.horizontal, 20)
    .padding(.bottom, 16)
    .padding(.top, 2)
  }

  @ViewBuilder private func toggle(_ title: String, _ isOn: Binding<Bool>) -> some View {
    if drawnControls {
      LabeledContent(title) { DrawnSwitch(isOn: isOn.wrappedValue) }
    } else {
      Toggle(title, isOn: isOn)
    }
  }

  private func hint(_ text: String, button: String, action: @escaping @MainActor () -> Void) -> some View {
    HStack {
      Text(text).foregroundStyle(.secondary)
      Spacer()
      Button(button, action: action)
    }
  }
}
