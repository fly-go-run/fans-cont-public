import Foundation

/// Everything `fan status` reports. Field names are the stable JSON contract for scripts and AI tools.
/// The CLI and the menu bar app both build their output from this.
public struct Snapshot: Encodable, Sendable {
  public struct Control: Encodable, Sendable {
    /// "system" | "fanscont" | "other"
    public let owner: String
    public let detail: String?
  }

  public struct Fan: Encodable, Sendable {
    public let index: Int
    public let actualRPM: Int
    public let targetRPM: Int?
    public let minRPM: Int
    public let maxRPM: Int
    public let mode: String
  }

  public struct Agent: Encodable, Sendable {
    /// state.json was updated recently by a live process.
    public let running: Bool
    public let auto: Bool
    public let bias: Double
    public let balance: String
    /// "smart" or "rules".
    public let mode: AdjustMode
    /// The custom steps, only in rules mode.
    public let rules: [FanRule]?
    public let state: AgentState?

    public init(
      running: Bool, auto: Bool, bias: Double, balance: String, state: AgentState?, mode: AdjustMode = .smart,
      rules: [FanRule]? = nil
    ) {
      self.running = running
      self.auto = auto
      self.bias = bias
      self.balance = balance
      self.mode = mode
      self.rules = rules
      self.state = state
    }

    /// Reads config.json and state.json. Cheap: no SMC, no helper.
    public static func read(now: Date = Date()) -> Agent {
      let config = AgentConfig.load()
      let state = AgentFiles.read(AgentState.self, from: AgentFiles.state)
      let running = state.map { $0.isAlive(now: now) && $0.mode != .off } ?? false
      return Agent(
        running: running || (state?.mode == .off && config.auto == false),
        auto: config.auto, bias: config.bias, balance: balanceLabel(config.bias), state: state,
        mode: config.mode, rules: config.activeRules)
    }
  }

  public struct Helper: Encodable, Sendable {
    public let available: Bool
    public let error: String?
    public let version: String?
    public let lease: Lease?
    public let cooldownUntil: Date?
    public let lastRelease: ReleaseEvent?
    public let hotLimit: Double?
  }

  public let model: String
  public let control: Control
  public let hotspot: SensorJSON?
  public let cpu: SensorJSON?
  public let gpu: SensorJSON?
  public let fans: [Fan]
  public let unlockFlag: Bool?
  public let agent: Agent
  public let helper: Helper
  /// Other fan programs whose main app is running: what stops FansCont from taking the fans.
  public let conflicts: [ConflictingProcess]
  /// Background components of other fan programs that are running. They don't block FansCont by themselves.
  public let helpers: [ConflictingProcess]

  /// One-shot capture for the CLI.
  public static func capture() throws -> Snapshot {
    try SnapshotReader(client: "cli").capture()
  }
}

/// Reads the SMC, the helper, the conflict scan and the agent files into a `Snapshot`.
/// Keeps the SMC connection and the sensor key list between calls, so polling is cheap.
/// Not thread-safe: use it from one queue. Every call blocks (SMC, synchronous XPC with a timeout).
public final class SnapshotReader: @unchecked Sendable {
  private let client: String
  private var hardware: SMCFanHardware?
  private var smc: SMC?
  private var hotspotKeys: [String] = []

  public init(client: String) {
    self.client = client
  }

  /// `skipDieSensorsIfAgentReports` leaves out the die sensor scan (hotspot/cpu/gpu are nil) when a live agent
  /// publishes a temperature in state.json, since the popup shows that one and would never use the scan.
  public func capture(helperTimeout: TimeInterval = 3, skipDieSensorsIfAgentReports: Bool = false) throws -> Snapshot {
    if smc == nil {
      let opened = try SMC()
      smc = opened
      hardware = SMCFanHardware(smc: opened)
    }
    guard let smc, let hardware else { throw FanControlError.noFans }
    let fans = try hardware.readFans()
    let agent = Snapshot.Agent.read()
    let state = agent.state

    var dieReadings: [SensorReading] = []
    if !(skipDieSensorsIfAgentReports && state?.reportsTemperature() == true) {
      if hotspotKeys.isEmpty {
        hotspotKeys = SensorScanner.hotspotKeys(smc: smc)
      }
      dieReadings = SensorScanner.read(smc: smc, keys: hotspotKeys)
    }
    let found = ConflictScanner.scanAll()
    let conflicts = found.filter { $0.kind == .app }
    let helpers = found.filter { $0.kind == .helper }

    let helper: Snapshot.Helper
    do {
      let response = try HelperClient(client: client).status(timeout: helperTimeout)
      helper = Snapshot.Helper(
        available: true,
        error: nil,
        version: response.version,
        lease: response.lease,
        cooldownUntil: response.cooldownUntil,
        lastRelease: response.lastRelease,
        hotLimit: response.hotLimit
      )
    } catch {
      helper = Snapshot.Helper(
        available: false,
        error: error.localizedDescription,
        version: nil,
        lease: nil,
        cooldownUntil: nil,
        lastRelease: nil,
        hotLimit: nil
      )
    }

    let control: Snapshot.Control
    if let lease = helper.lease, lease.client == Identity.agentClient {
      let level = state?.level.map { "level \($0)" } ?? "holding"
      control = Snapshot.Control(owner: "fanscont", detail: "auto · \(level)")
    } else if let lease = helper.lease {
      control = Snapshot.Control(owner: "fanscont", detail: "manual (\(lease.client)), \(formatRemaining(lease.expiresAt)) left")
    } else if fans.contains(where: { $0.mode == .manual }) {
      let names = (conflicts + helpers).map(\.name).joined(separator: ", ")
      control = Snapshot.Control(owner: "other", detail: names.isEmpty ? "fans are manual but no known controller is running" : names)
    } else {
      control = Snapshot.Control(owner: "system", detail: nil)
    }

    return Snapshot(
      model: HardwareInfo.model,
      control: control,
      hotspot: dieReadings.max { $0.value < $1.value }.map(SensorJSON.init),
      cpu: SensorScanner.hottest(dieReadings, in: .cpu).map(SensorJSON.init),
      gpu: SensorScanner.hottest(dieReadings, in: .gpu).map(SensorJSON.init),
      fans: fans.map {
        Snapshot.Fan(
          index: $0.index,
          actualRPM: Int($0.actualRPM.rounded()),
          targetRPM: $0.mode == .manual ? $0.targetRPM.map { Int($0.rounded()) } : nil,
          minRPM: Int($0.minRPM.rounded()),
          maxRPM: Int($0.maxRPM.rounded()),
          mode: $0.mode?.label ?? "unreadable"
        )
      },
      unlockFlag: hardware.unlockFlag,
      agent: agent,
      helper: helper,
      conflicts: conflicts,
      helpers: helpers
    )
  }
}

public struct SensorJSON: Encodable, Sendable {
  public let key: String
  public let celsius: Double

  public init(_ reading: SensorReading) {
    key = reading.key
    celsius = (reading.value * 10).rounded() / 10
  }
}

extension AgentState {
  /// The agent that wrote this is still running: state.json is recent and its pid exists.
  public func isAlive(now: Date = Date()) -> Bool {
    now.timeIntervalSince(updatedAt) < 15 && kill(pid, 0) == 0
  }
}

extension AgentState {
  /// A live agent publishes a temperature: what the popup shows in preference to its own readings.
  public func reportsTemperature(now: Date = Date()) -> Bool {
    isAlive(now: now) && temperature != nil
  }
}

public func balanceLabel(_ bias: Double) -> String {
  switch bias {
  case ..<(-0.75): return "quietest"
  case ..<(-0.2): return "quieter"
  case ...0.2: return "balanced"
  case ...0.75: return "cooler"
  default: return "coolest"
  }
}

public func formatRemaining(_ date: Date) -> String {
  formatSeconds(max(0, date.timeIntervalSinceNow))
}

public func formatAgo(_ date: Date) -> String {
  formatSeconds(max(0, -date.timeIntervalSinceNow)) + " ago"
}

public func formatSeconds(_ seconds: TimeInterval) -> String {
  let total = Int(seconds.rounded())
  if total >= 3600 { return "\(total / 3600)h \(total % 3600 / 60)m" }
  if total >= 60 { return "\(total / 60)m \(total % 60)s" }
  return "\(total)s"
}
