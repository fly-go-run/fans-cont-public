import Foundation

/// The agent and its clients talk through three plain files, so people and AI tools can read
/// and edit them directly:
///
///   config.json   what the user wants (written by `fan`, the app, or by hand; the agent reloads it)
///   state.json    what the agent is doing right now and why (written by the agent)
///   events.jsonl  decision history, one JSON object per line (appended by the agent)
public enum AgentFiles {
  /// Tests and smoke runs set this to a scratch folder so they never touch the real files.
  public static let supportDirectoryVariable = "FANSCONT_SUPPORT_DIR"

  public static var directory: URL {
    if let override = ProcessInfo.processInfo.environment[supportDirectoryVariable], !override.isEmpty {
      return URL(fileURLWithPath: override, isDirectory: true)
    }
    return FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent("Library/Application Support/FansCont", isDirectory: true)
  }

  public static var config: URL { directory.appendingPathComponent("config.json") }
  public static var state: URL { directory.appendingPathComponent("state.json") }
  public static var events: URL { directory.appendingPathComponent("events.jsonl") }

  /// Rotate events.jsonl to events.1.jsonl past this size.
  static let maxEventsBytes = 2_000_000

  public static func read<T: Decodable>(_ type: T.Type, from url: URL) -> T? {
    guard let data = try? Data(contentsOf: url) else { return nil }
    return try? IPCCoding.decoder().decode(type, from: data)
  }

  public static func write<T: Encodable>(_ value: T, to url: URL) throws {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let encoder = IPCCoding.encoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    try encoder.encode(value).write(to: url, options: .atomic)
  }

  public static func append(_ event: AgentEvent) {
    guard var line = try? IPCCoding.encoder().encode(event) else { return }
    line.append(0x0A)
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

    let path = events.path
    if let size = (try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? Int, size > maxEventsBytes {
      let rotated = directory.appendingPathComponent("events.1.jsonl")
      try? FileManager.default.removeItem(at: rotated)
      try? FileManager.default.moveItem(at: events, to: rotated)
    }
    if let handle = FileHandle(forWritingAtPath: path) {
      defer { try? handle.close() }
      _ = try? handle.seekToEnd()
      try? handle.write(contentsOf: line)
    } else {
      try? line.write(to: events)
    }
  }

  public static func readEvents(since: Date? = nil) -> [AgentEvent] {
    guard let text = try? String(contentsOf: events, encoding: .utf8) else { return [] }
    let decoder = IPCCoding.decoder()
    return text.split(separator: "\n").compactMap { line in
      guard let event = try? decoder.decode(AgentEvent.self, from: Data(line.utf8)) else { return nil }
      if let since, event.at < since { return nil }
      return event
    }
  }
}

/// What the user wants. Every field is optional in the file; missing ones take the defaults.
public struct AgentConfig: Codable, Equatable, Sendable {
  /// false = leave the fans to macOS entirely.
  public var auto: Bool
  /// -1 = as quiet as possible … 0 = balanced … +1 = as cool as possible.
  public var bias: Double
  /// On battery, shift `bias` toward quiet by `BatteryBias.shift`.
  public var quieterOnBattery: Bool
  /// "smart": the bias above drives the levels. "rules": the user's own steps below. Rules mode needs valid `rules`;
  /// without them the mode is smart (see `init(from:)`).
  public var mode: AdjustMode
  /// The user's steps. Kept while the mode is smart, so switching back doesn't lose them.
  public var rules: [FanRule]?

  public init(
    auto: Bool = true, bias: Double = 0, quieterOnBattery: Bool = true, mode: AdjustMode = .smart,
    rules: [FanRule]? = nil
  ) {
    self.auto = auto
    self.bias = bias
    self.quieterOnBattery = quieterOnBattery
    let repaired = rules.flatMap(RuleSet.normalized)
    self.rules = repaired
    self.mode = repaired == nil ? .smart : mode
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    auto = try container.decodeIfPresent(Bool.self, forKey: .auto) ?? true
    bias = min(1, max(-1, try container.decodeIfPresent(Double.self, forKey: .bias) ?? 0))
    quieterOnBattery = try container.decodeIfPresent(Bool.self, forKey: .quieterOnBattery) ?? true
    // Unreadable values here must not cost the user the settings above, so they fall back instead of throwing.
    let wanted = (try? container.decodeIfPresent(AdjustMode.self, forKey: .mode)) ?? nil
    let raw = (try? container.decodeIfPresent([FanRule].self, forKey: .rules)) ?? nil
    let repaired = raw.flatMap(RuleSet.normalized)
    rules = repaired
    mode = repaired == nil ? .smart : (wanted ?? .smart)
  }

  /// The steps the agent follows: only in rules mode.
  public var activeRules: [FanRule]? { mode == .rules ? rules : nil }

  /// The same settings in another mode. The first switch to rules starts from "均衡".
  public func switching(to mode: AdjustMode) -> AgentConfig {
    var next = self
    switch mode {
    case .smart:
      next.mode = .smart
    case .rules:
      if next.rules == nil { next.rules = RulePresets.balanced.rules }
      next.mode = .rules
    }
    return next
  }

  /// New steps, and the mode becomes rules (you only set steps to use them). Repaired like a loaded file; nil if
  /// nothing usable is left.
  public func settingRules(_ rules: [FanRule]) -> AgentConfig? {
    guard let repaired = RuleSet.normalized(rules) else { return nil }
    var next = self
    next.rules = repaired
    next.mode = .rules
    return next
  }

  public static func load() -> AgentConfig {
    AgentFiles.read(AgentConfig.self, from: AgentFiles.config) ?? AgentConfig()
  }

  public func save() throws {
    try AgentFiles.write(self, to: AgentFiles.config)
  }
}

/// What the agent is doing right now. Rewritten whenever the decision or the temperature changes (see `StateWriteGate`),
/// and at least every few seconds.
public struct AgentState: Codable, Equatable, Sendable {
  public enum Mode: String, Codable, Sendable {
    /// Fans are with macOS because nothing needs our help.
    case system
    /// We hold the fans.
    case holding
    /// Someone else (e.g. `fan set`) holds them; we wait.
    case override
    /// config.auto is false.
    case off
    /// Can't read sensors or reach the helper.
    case error
  }

  public let updatedAt: Date
  public let mode: Mode
  /// One sentence a person can read, e.g. "CPU 91°C and rising — holding level 3 of 7".
  public let reason: String
  /// Smoothed control temperature (°C) and its trend (°C per minute).
  public let temperature: Double?
  public let trend: Double?
  public let level: Int?
  public let targets: [FanTarget]?
  /// The preference from config.json.
  public let bias: Double
  public let pid: Int32
  /// The preference the controller actually uses (differs from `bias` on battery). nil = same as `bias`.
  public let effectiveBias: Double?
  /// Running on battery power. nil = unknown.
  public let onBattery: Bool?
  /// The helper's thermal protection handed the fans back to macOS and refuses leases until then.
  public let cooldownUntil: Date?
  /// Fans that should be spinning but have read 0 rpm for a while (indexes). nil or empty = none.
  public let fanFault: [Int]?
  /// "rules" while the custom steps drive the fans; absent in smart mode.
  public let adjust: AdjustMode?
  /// The step in force while we hold the fans in rules mode, e.g. `{"above": 90, "percent": 60}`.
  public let rule: FanRule?
  /// While `mode` is `override`: the helper client whose lease we are waiting out (`cli`, `app-boost`, `app-preview`).
  public let overrideClient: String?

  public init(
    updatedAt: Date,
    mode: Mode,
    reason: String,
    temperature: Double?,
    trend: Double?,
    level: Int?,
    targets: [FanTarget]?,
    bias: Double,
    pid: Int32,
    effectiveBias: Double? = nil,
    onBattery: Bool? = nil,
    cooldownUntil: Date? = nil,
    fanFault: [Int]? = nil,
    adjust: AdjustMode? = nil,
    rule: FanRule? = nil,
    overrideClient: String? = nil
  ) {
    self.updatedAt = updatedAt
    self.mode = mode
    self.reason = reason
    self.temperature = temperature
    self.trend = trend
    self.level = level
    self.targets = targets
    self.bias = bias
    self.pid = pid
    self.effectiveBias = effectiveBias
    self.onBattery = onBattery
    self.cooldownUntil = cooldownUntil
    self.fanFault = fanFault
    self.adjust = adjust
    self.rule = rule
    self.overrideClient = overrideClient
  }
}

public struct AgentEvent: Codable, Equatable, Sendable {
  public enum Kind: String, Codable, Sendable {
    case start, stop, engage, release, level, override, error, config
    /// Thermal protection started, a fan fault appeared or cleared, the Mac slept or woke.
    case protection, fault, sleep, wake
  }

  public let at: Date
  public let kind: Kind
  public let detail: String
  public let temperature: Double?
  public let level: Int?
  public let bias: Double?

  public init(at: Date, kind: Kind, detail: String, temperature: Double? = nil, level: Int? = nil, bias: Double? = nil) {
    self.at = at
    self.kind = kind
    self.detail = detail
    self.temperature = temperature
    self.level = level
    self.bias = bias
  }
}

/// A lease held by anyone but the agent (e.g. `fan set`) is a manual override that the agent waits out.
public enum ManualOverride {
  /// While waiting, the agent asks the helper this often whether the override is still there.
  public static let recheckInterval: TimeInterval = 5
  /// The settings window's 5-second preview is gone as soon as it is cancelled, and the agent should be back quickly.
  public static let previewRecheckInterval: TimeInterval = 1

  public static func recheckInterval(forClient client: String) -> TimeInterval {
    client == RulePreview.client ? previewRecheckInterval : recheckInterval
  }

  public static func isActive(lease: Lease?, now: Date) -> Bool {
    guard let lease else { return false }
    return lease.client != Identity.agentClient && lease.expiresAt > now
  }
}

/// Decides when the agent rewrites state.json: right away when the mode, the level or the temperature shown
/// (whole degrees, as the popup rounds it) changes, otherwise at least every `refresh` seconds.
public struct StateWriteGate: Sendable {
  public let refresh: TimeInterval
  private var last: (mode: AgentState.Mode, level: Int?, temperature: Int?, at: Date)?

  public init(refresh: TimeInterval = 5) {
    self.refresh = refresh
  }

  /// True if `state` should be written now. Remembers it as the last write when it says yes.
  public mutating func shouldWrite(_ state: AgentState, force: Bool = false) -> Bool {
    let temperature = state.temperature.map { Int($0.rounded()) }
    if !force, let last, last.mode == state.mode, last.level == state.level, last.temperature == temperature,
      state.updatedAt.timeIntervalSince(last.at) < refresh
    {
      return false
    }
    last = (state.mode, state.level, temperature, state.updatedAt)
    return true
  }
}

/// "Quieter on battery": the preference moves this far toward quiet while on battery (two slider stops).
public enum BatteryBias {
  public static let shift = 0.5

  public static func effective(_ bias: Double, onBattery: Bool, enabled: Bool) -> Double {
    guard enabled, onBattery else { return bias }
    return max(-1, bias - shift)
  }
}
