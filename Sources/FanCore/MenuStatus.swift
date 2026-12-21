import Foundation

/// The "quiet ↔ cool" preference as the menu bar app shows it: nine stops of 0.25, same as `fan quieter | cooler`.
public enum BiasScale {
  public static let step = 0.25
  public static let range: ClosedRange<Double> = -1...1

  /// Nearest stop, clamped to the range. Hand-edited values like 0.1 land on 0.0.
  public static func snap(_ bias: Double) -> Double {
    guard bias.isFinite else { return 0 }
    let clamped = min(range.upperBound, max(range.lowerBound, bias))
    return (clamped / step).rounded() * step + 0  // + 0 turns -0.0 into 0.0
  }

  /// Spoken value for VoiceOver.
  public static func label(_ bias: Double) -> String {
    switch snap(bias) {
    case ..<(-0.75): return "最安静"
    case ..<(-0.2): return "偏安静"
    case ...0.2: return "均衡"
    case ...0.75: return "偏凉快"
    default: return "最凉快"
    }
  }
}

/// What the popup and the icon need, boiled down from files and (while the popup is open) live readings.
public struct StatusInput: Equatable, Sendable {
  /// Only what a live read adds on top of the agent files. nil while the popup is closed.
  public struct Live: Equatable, Sendable {
    /// Hottest CPU/GPU die sensor.
    public var temperature: Double?
    public var fanRPM: [Int]
    public var helperAvailable: Bool
    public var cooldownUntil: Date?
    /// End of a manual lease (`fan set`, or "全速运行") held by a client other than the agent.
    public var manualLeaseUntil: Date?
    /// The manual lease is the app's own "全速运行 30 分钟".
    public var manualLeaseIsFullSpeed: Bool
    /// Display names of other fan programs whose main app is running. These stop FansCont from taking the fans.
    public var conflicts: [String]
    /// Display names of other fan programs' background components that are running. They don't stop FansCont;
    /// they only help name who holds the fans when someone has put them in manual mode.
    public var helpers: [String]
    /// Fans are in manual mode but not because of us.
    public var otherHoldsFans: Bool
    /// At least one fan is in manual mode, whoever put it there. False: every fan is with macOS.
    public var fansManual: Bool

    public init(
      temperature: Double?, fanRPM: [Int], helperAvailable: Bool = true, cooldownUntil: Date? = nil,
      manualLeaseUntil: Date? = nil, manualLeaseIsFullSpeed: Bool = false, conflicts: [String] = [],
      helpers: [String] = [], otherHoldsFans: Bool = false, fansManual: Bool = false
    ) {
      self.temperature = temperature
      self.fanRPM = fanRPM
      self.helperAvailable = helperAvailable
      self.cooldownUntil = cooldownUntil
      self.manualLeaseUntil = manualLeaseUntil
      self.manualLeaseIsFullSpeed = manualLeaseIsFullSpeed
      self.conflicts = conflicts
      self.helpers = helpers
      self.otherHoldsFans = otherHoldsFans
      self.fansManual = fansManual
    }
  }

  public var now: Date
  public var auto: Bool
  public var bias: Double
  /// Smart (the slider) or the user's own steps.
  public var mode: AdjustMode
  public var state: AgentState?
  /// state.json is recent and its writer is alive.
  public var agentRunning: Bool
  /// SMAppService says the helper or agent is waiting for approval in System Settings.
  public var needsApproval: Bool
  /// Right after login the agent may not have started yet; don't call that a problem.
  public var suppressAgentNotice: Bool
  /// The app can re-register and restart its background services (only true when running from /Applications).
  public var canRestartServices: Bool
  /// The last change the user made couldn't be written to config.json.
  public var saveFailed: Bool
  public var live: Live?
  /// A smoothed die reading the app took itself for the menu bar, when neither the agent nor a live read has one.
  public var ownTemperature: Double?

  public init(
    now: Date, auto: Bool, bias: Double, mode: AdjustMode = .smart, state: AgentState?, agentRunning: Bool,
    needsApproval: Bool = false, suppressAgentNotice: Bool = false, canRestartServices: Bool = false,
    saveFailed: Bool = false, live: Live? = nil, ownTemperature: Double? = nil
  ) {
    self.now = now
    self.auto = auto
    self.bias = bias
    self.mode = mode
    self.state = state
    self.agentRunning = agentRunning
    self.needsApproval = needsApproval
    self.suppressAgentNotice = suppressAgentNotice
    self.canRestartServices = canRestartServices
    self.saveFailed = saveFailed
    self.live = live
    self.ownTemperature = ownTemperature
  }

  /// config.json + state.json only: what the app reads every few seconds while the popup is closed.
  public static func fromFiles(
    now: Date = Date(), needsApproval: Bool = false, suppressAgentNotice: Bool = false,
    canRestartServices: Bool = false
  ) -> StatusInput {
    let config = AgentConfig.load()
    let state = AgentFiles.read(AgentState.self, from: AgentFiles.state)
    return StatusInput(
      now: now, auto: config.auto, bias: config.bias, mode: config.mode, state: state,
      agentRunning: state?.isAlive(now: now) ?? false,
      needsApproval: needsApproval, suppressAgentNotice: suppressAgentNotice,
      canRestartServices: canRestartServices)
  }
}

extension Snapshot {
  /// The same facts as `fan status`, reduced to what the popup shows.
  public func statusInput(
    now: Date = Date(), needsApproval: Bool = false, suppressAgentNotice: Bool = false,
    canRestartServices: Bool = false
  ) -> StatusInput {
    // The settings window's preview lease lasts seconds and is no manual setting of the user's.
    let manualLease = helper.lease.flatMap { $0.client == Identity.agentClient || RulePreview.isPreview($0) ? nil : $0 }
    // Fans in manual mode with only a known program's leftover component around: nobody is steering them, and
    // the helper lets FansCont take over, so this isn't "someone else is in control".
    let onlyLeftovers = conflicts.isEmpty && !helpers.isEmpty && helpers.allSatisfy(\.isKnown)
    func names(_ processes: [ConflictingProcess]) -> [String] {
      var names: [String] = []
      for name in processes.map(\.displayName) where !names.contains(name) {
        names.append(name)
      }
      return names
    }
    return StatusInput(
      now: now, auto: agent.auto, bias: agent.bias, mode: agent.mode, state: agent.state,
      agentRunning: agent.state?.isAlive(now: now) ?? false,
      needsApproval: needsApproval, suppressAgentNotice: suppressAgentNotice,
      canRestartServices: canRestartServices,
      live: StatusInput.Live(
        temperature: hotspot?.celsius,
        fanRPM: fans.map(\.actualRPM),
        helperAvailable: helper.available,
        cooldownUntil: helper.cooldownUntil,
        manualLeaseUntil: manualLease?.expiresAt,
        manualLeaseIsFullSpeed: manualLease.map(FullSpeed.isFullSpeed) ?? false,
        conflicts: names(conflicts),
        helpers: names(helpers),
        otherHoldsFans: control.owner == "other" && !onlyLeftovers,
        fansManual: fans.contains { $0.mode == FanMode.manual.label }))
  }
}

/// Which glyph the menu bar icon uses.
public enum MenuIcon: String, CaseIterable, Sendable {
  /// macOS is in charge and nothing needs help. Also used while another fan program is around: that is the
  /// user's own choice, not a fault.
  case system
  /// FansCont is driving the fans.
  case auto
  /// A manual setting (`fan set`) holds the fans.
  case manual
  /// Automatic speed-up is switched off.
  case off
  /// Something needs the user's attention: approval, services down, protection, a fan fault, a failed control or save.
  case attention
}

/// An extra line under the status, for something wrong on top of an otherwise normal state. Everything that
/// changes who is in charge is the headline instead.
public struct Notice: Equatable, Sendable {
  public enum Kind: Equatable, Sendable {
    /// A fan that should be spinning isn't.
    case fanFault
    case saveFailed
  }

  public let kind: Kind
  public let text: String
}

/// The one thing the user may need to do, shown as the first row below the divider.
public enum PrimaryAction: Equatable, Sendable {
  case fullSpeed
  case endFullSpeed
  case endManual
  case openLoginItemsSettings
  case restartServices

  public var title: String {
    switch self {
    case .fullSpeed: return "全速运行 30 分钟"
    case .endFullSpeed: return "结束全速"
    case .endManual: return "结束手动设置"
    case .openLoginItemsSettings: return "打开登录项设置"
    case .restartServices: return "重新启动后台服务"
    }
  }
}

/// Everything the popup and the status item show, derived from `StatusInput`. Pure.
///
/// The headline says who is in charge of the fans or what happened, nothing else. The detail line adds numbers
/// (temperature, speeds, time left) and at most a short reason. A state is said once, in the headline; the notice
/// is only for a fault or a failed save on top of a normal state.
public struct MenuStatus: Equatable, Sendable {
  public let icon: MenuIcon
  public let headline: String
  /// Small print under the headline. nil when there is nothing to add.
  public let detail: String?
  public let notice: Notice?
  /// The first menu row, when something can be done.
  public let primaryAction: PrimaryAction?
  public let showsAutoSwitch: Bool
  /// Only while FansCont can move the fans.
  public let showsBias: Bool
  public let auto: Bool
  public let bias: Double
  /// The control temperature for the optional menu bar number: the agent's smoothed value when it has one,
  /// else the app's own smoothed reading. Not part of `detail`, which only the popup shows.
  public let menuBarTemperature: Double?
  /// On battery the controller leans quieter than the slider says.
  public let quieterOnBattery: Bool
  /// The custom steps are in use: no slider, and the popup names the step in force.
  public let usesRules: Bool
  /// Rules mode while the agent drives the fans at a step: what the settings chart marks as "now".
  public let activeRule: FanRule?

  public init(
    icon: MenuIcon, headline: String, detail: String?, notice: Notice? = nil, primaryAction: PrimaryAction? = nil,
    showsAutoSwitch: Bool = true, showsBias: Bool = false, auto: Bool = true, bias: Double = 0,
    menuBarTemperature: Double? = nil, quieterOnBattery: Bool = false, usesRules: Bool = false,
    activeRule: FanRule? = nil
  ) {
    self.icon = icon
    self.headline = headline
    self.detail = detail
    self.notice = notice
    self.primaryAction = primaryAction
    self.showsAutoSwitch = showsAutoSwitch
    self.showsBias = showsBias
    self.auto = auto
    self.bias = bias
    self.menuBarTemperature = menuBarTemperature
    self.quieterOnBattery = quieterOnBattery
    self.usesRules = usesRules
    self.activeRule = activeRule
  }

  /// The settings window may offer "试听 5 秒": FansCont can move the fans and nothing manual holds them. The same
  /// condition as "全速运行 30 分钟".
  public var allowsPreview: Bool { primaryAction == .fullSpeed }

  /// "61°" for the menu bar. nil when there is no reading.
  public var menuBarTemperatureText: String? {
    menuBarTemperature.map { "\(Int($0.rounded()))°" }
  }

  /// Tooltip and VoiceOver hint for the preference slider. Says why the fans may run quieter than it reads.
  public var biasHelp: String {
    let base = "高温时自动提速，偏向更安静还是更凉快"
    return quieterOnBattery ? base + "。用电池时会更安静一些" : base
  }

  public func replacingDetail(_ detail: String?) -> MenuStatus {
    MenuStatus(
      icon: icon, headline: headline, detail: detail, notice: notice, primaryAction: primaryAction,
      showsAutoSwitch: showsAutoSwitch, showsBias: showsBias, auto: auto, bias: bias,
      menuBarTemperature: menuBarTemperature, quieterOnBattery: quieterOnBattery, usesRules: usesRules,
      activeRule: activeRule)
  }

  /// VoiceOver label for the status item.
  public var iconLabel: String {
    switch icon {
    case .system:
      // Another program in charge (or around) is part of the headline; plain macOS control is the default.
      if headline.isEmpty { return "FansCont，风扇由 macOS 控制" }
      return headline.hasPrefix("FansCont") ? headline : "FansCont，" + headline
    case .auto: return "FansCont，正在调节风扇"
    case .manual: return primaryAction == .endFullSpeed ? "FansCont，风扇全速运行中" : "FansCont，风扇已手动固定"
    case .off: return "FansCont，风扇由 macOS 控制，高温时自动提速已关闭"
    case .attention: return "FansCont，需要注意：" + (notice?.text ?? headline)
    }
  }

  /// Headline and detail as VoiceOver should read them.
  public var accessibleSummary: String {
    ([headline] + [detail].compactMap { $0 }).joined(separator: "，")
  }

  public static func make(_ input: StatusInput) -> MenuStatus {
    let state = input.agentRunning ? input.state : nil
    let live = input.live
    let manual: Bool
    var leaseUntil: Date?
    var fullSpeed = false
    if let live {
      leaseUntil = live.manualLeaseUntil
      manual = leaseUntil != nil
      fullSpeed = manual && live.manualLeaseIsFullSpeed
    } else {
      // A preview lease (settings window) is no manual setting of the user's.
      manual = state?.mode == .override && state?.overrideClient != RulePreview.client
    }

    let temperature = state?.temperature ?? live?.temperature
    let temperatureText = temperature.map { "\(Int($0.rounded()))°C" }
    let fansText = live.flatMap { $0.fanRPM.isEmpty ? nil : fanText($0.fanRPM) }
    let numbers = [temperatureText, fansText]
    // Said only when the fans are seen to be with macOS; with no live read (popup closed) or a fan in manual
    // mode there is nothing to base it on.
    let macOSHasThem = live.map { !$0.fansManual && !$0.otherHoldsFans } ?? false
    let withMacOS: String? = macOSHasThem ? "风扇暂由 macOS 控制" : nil
    let helperUp = live?.helperAvailable ?? true
    // Without automatic speed-up and without a manual setting, FansCont isn't trying to do anything.
    let active = input.auto || manual
    let cooldownEnds = [live?.cooldownUntil, state?.cooldownUntil].compactMap { $0 }.max().flatMap { $0 > input.now ? $0 : nil }
    let programs = live?.conflicts ?? []
    let helpers = live?.helpers ?? []
    // Fans in manual mode that aren't ours. A stale "holding" in state.json with nobody known to blame is just
    // the moment right after our own hand-back, when the mode still reads manual.
    let otherHolds = (live?.otherHoldsFans ?? false) && !manual && (!programs.isEmpty || !helpers.isEmpty || state?.mode != .holding)

    var icon = MenuIcon.system
    let headline: String
    var detail: [String?] = numbers
    var action: PrimaryAction? = helperUp ? .fullSpeed : nil
    var showsSwitch = true
    var showsBias = false
    // Whether a fan fault may be added on top of this state.
    var faultMayShow = false
    var needsAttention = false

    if input.needsApproval {
      headline = "需要允许在后台运行"
      detail = ["允许前，风扇由 macOS 控制"]
      action = .openLoginItemsSettings
      showsSwitch = false
      needsAttention = true
    } else if active && (!helperUp || (!input.agentRunning && !manual && !input.suppressAgentNotice)) {
      headline = "后台服务没有响应"
      detail = [otherHolds ? heldBy(programs, helpers) : withMacOS, temperatureText]
      action = input.canRestartServices ? .restartServices : nil
      showsSwitch = false
      needsAttention = true
    } else if active, let until = cooldownEnds {
      headline = "过热保护中，风扇由 macOS 控制"
      detail = [recoveryText(until.timeIntervalSince(input.now)), temperatureText]
      action = nil
      needsAttention = true
    } else if manual {
      headline = fullSpeed ? "全速运行中" : "风扇已手动固定"
      detail = [leaseUntil.map { "还剩 \(durationText($0.timeIntervalSince(input.now)))" }, temperatureText]
      icon = .manual
      action = fullSpeed ? .endFullSpeed : .endManual
      faultMayShow = true
    } else if otherHolds {
      // A fact about the fans, so it outranks the switch being off.
      headline = heldBy(programs, helpers)
      // A program we can name will give the fans back when it quits; for an unknown one nothing is promised.
      let named = (programs.isEmpty ? helpers : programs).count == 1
      // The longer sentence leaves no room for the speed on one line (and a bare "rpm" on a second one reads badly).
      detail = [input.auto ? (named ? "FansCont 已暂停，它退出后恢复" : "FansCont 已暂停") : nil, temperatureText, named && input.auto ? nil : fansText]
      icon = input.auto ? .system : .off
      action = nil
    } else if !input.auto {
      headline = "风扇由 macOS 控制"
      icon = .off
    } else if let first = programs.first {
      headline = "FansCont 已暂停"
      detail = ["\(first)\(programs.count > 1 ? " 等" : " ")退出后恢复", temperatureText]
      action = nil
    } else if state?.mode == .error {
      headline = "FansCont 暂时无法控制风扇"
      detail = [withMacOS, temperatureText]
      action = nil
      faultMayShow = true
      needsAttention = true
    } else if let state, state.mode == .holding {
      headline = holdingHeadline(state)
      icon = .auto
      showsBias = true
      faultMayShow = true
    } else {
      headline = "风扇由 macOS 控制"
      showsBias = true
      faultMayShow = true
    }

    var notice: Notice?
    if showsSwitch, input.saveFailed {
      // Feedback on what the user just did, wherever the switch is shown.
      notice = Notice(kind: .saveFailed, text: "设置没能保存，请再试一次")
    } else if active, faultMayShow, let faults = state?.fanFault, !faults.isEmpty {
      notice = Notice(kind: .fanFault, text: fanFaultText(faults, fanCount: live?.fanRPM.count))
    }

    let bias = BiasScale.snap(input.bias)
    let quieter = state?.onBattery == true && BiasScale.snap(state?.effectiveBias ?? input.bias) < bias
    let parts = detail.compactMap { $0 }

    return MenuStatus(
      icon: needsAttention || notice != nil ? .attention : icon,
      headline: headline,
      detail: parts.isEmpty ? nil : parts.joined(separator: " · "),
      notice: notice,
      primaryAction: action,
      showsAutoSwitch: showsSwitch,
      showsBias: showsBias && input.mode == .smart,
      auto: input.auto,
      bias: bias,
      menuBarTemperature: temperature ?? input.ownTemperature,
      quieterOnBattery: quieter && input.mode == .smart,
      usesRules: input.mode == .rules,
      activeRule: input.mode == .rules && state?.mode == .holding && (state?.level ?? 1) > 0 ? state?.rule : nil)
  }

  // MARK: headline

  /// Whether FansCont is speeding the fans up or easing off before the hand-back. No trend and no top step: the
  /// numbers below say how hot it is and how fast the fans run ("全速" belongs to the menu row).
  static func holdingHeadline(_ state: AgentState) -> String {
    guard let level = state.level else { return "FansCont 正在提速" }
    if level <= 0 { return "FansCont 正在降速" }
    return "FansCont 正在提速"
  }

  /// The fastest fan only: two numbers side by side read like a range.
  static func fanText(_ rpm: [Int]) -> String {
    guard let fastest = rpm.max(), fastest >= 100 else { return "风扇已停" }
    return "\(fastest) rpm"
  }

  /// Who to name when other fans are being held: only when it is clear, since a wrong name is worse than "其他程序".
  static func heldBy(_ programs: [String], _ helpers: [String]) -> String {
    let candidates = programs.isEmpty ? helpers : programs
    return candidates.count == 1 ? "风扇由 \(candidates[0]) 控制" : "风扇由其他程序控制"
  }

  /// "8 分钟", "1 小时 5 分钟", "不到 1 分钟".
  public static func durationText(_ seconds: TimeInterval) -> String {
    guard seconds >= 60 else { return "不到 1 分钟" }
    let minutes = Int((seconds / 60).rounded(.up))
    guard minutes >= 60 else { return "\(minutes) 分钟" }
    let hours = minutes / 60
    let rest = minutes % 60
    return rest == 0 ? "\(hours) 小时" : "\(hours) 小时 \(rest) 分钟"
  }

  /// "1 分钟内恢复", "约 3 分钟后恢复". Shared by the popup and the notification. The non-breaking spaces keep
  /// the phrase from splitting at the end of a line.
  public static func recoveryText(_ remaining: TimeInterval) -> String {
    guard remaining > 60 else { return "1 分钟内恢复" }
    return "约\u{00A0}" + durationText(remaining).replacingOccurrences(of: " ", with: "\u{00A0}") + "后恢复"
  }

  /// "风扇转速异常", or "风扇 2 转速异常" when there is more than one fan and only some are at fault.
  /// `faults` are 0-based fan indexes, as in state.json.
  public static func fanFaultText(_ faults: [Int], fanCount: Int?) -> String {
    let indexes = Array(Set(faults)).sorted()
    if indexes.isEmpty || (fanCount.map { $0 <= 1 || indexes.count >= $0 } ?? false) {
      return "风扇转速异常"
    }
    return "风扇 \(indexes.map { String($0 + 1) }.joined(separator: "、")) 转速异常"
  }
}
