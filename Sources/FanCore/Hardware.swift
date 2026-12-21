import Foundation

/// Fan mode as reported by `F<n>Md`.
/// Measured on M3 Pro / macOS 27: 1 = manual, 3 = system. Writing 0 makes firmware switch to 3.
public enum FanMode: Equatable, Sendable {
  case manual
  case system
  case other(UInt32)

  public init(raw: UInt32) {
    switch raw {
    case 1: self = .manual
    case 0, 3: self = .system
    default: self = .other(raw)
    }
  }

  public var label: String {
    switch self {
    case .manual: return "manual"
    case .system: return "system"
    case .other(let raw): return "unknown(\(raw))"
    }
  }
}

public struct FanState: Equatable, Sendable {
  public let index: Int
  public let actualRPM: Double
  public let targetRPM: Double?
  public let minRPM: Double
  public let maxRPM: Double
  public let mode: FanMode?
  public let modeRaw: UInt32?

  public init(
    index: Int,
    actualRPM: Double,
    targetRPM: Double?,
    minRPM: Double,
    maxRPM: Double,
    mode: FanMode?,
    modeRaw: UInt32?
  ) {
    self.index = index
    self.actualRPM = actualRPM
    self.targetRPM = targetRPM
    self.minRPM = minRPM
    self.maxRPM = maxRPM
    self.mode = mode
    self.modeRaw = modeRaw
  }

  public func clamp(_ rpm: Double) -> Double {
    min(maxRPM, max(minRPM, rpm))
  }
}

/// Everything the helper needs from the hardware. `SMCFanHardware` is the real one; tests use a fake.
public protocol FanHardware: AnyObject {
  func readFans() throws -> [FanState]
  /// Hottest die sensor (CPU / GPU), or nil if nothing plausible could be read.
  func hotspot() -> SensorReading?
  /// Switch the given fans to manual mode, using the Ftst unlock when the firmware requires it.
  func takeManual(_ indexes: [Int]) throws
  func writeTarget(fan: Int, rpm: Double) throws
  /// Give every fan back to the system and clear the unlock flag.
  func releaseAll() throws
}

public final class SMCFanHardware: FanHardware {
  private let smc: SMC
  private let modeKeyFormat: String?
  private let hasUnlockKey: Bool
  private lazy var hotspotKeys: [String] = SensorScanner.hotspotKeys(smc: smc)
  /// The hottest keys from the last full scan. Polling only these between full scans cuts SMC
  /// round trips by ~10x; the hot spot rarely moves faster than `fullScanInterval`.
  private var hotSubset: [String] = []
  private var lastFullScan = Date.distantPast
  public var fullScanInterval: TimeInterval = 10
  public var hotSubsetSize = 8

  /// How long to keep retrying the mode write after setting Ftst.
  public var unlockTimeout: TimeInterval = 10

  public init(smc: SMC) {
    self.smc = smc
    self.modeKeyFormat = [FanKey.modeUpper, FanKey.modeLower].first { smc.exists(FanKey.format($0, index: 0)) }
    self.hasUnlockKey = smc.exists(FanKey.unlock)
  }

  public var unlockFlag: Bool? {
    guard hasUnlockKey, let value = try? smc.read(FanKey.unlock) else { return nil }
    return value.uintValue == 1
  }

  public func fanCount() throws -> Int {
    Int(try smc.read(FanKey.count).uintValue ?? 0)
  }

  public func readFans() throws -> [FanState] {
    try (0..<fanCount()).map(readFan)
  }

  public func readFan(_ index: Int) throws -> FanState {
    let modeRaw = modeKeyFormat.flatMap { try? smc.read(FanKey.format($0, index: index)).uintValue }
    return FanState(
      index: index,
      actualRPM: try readRPM(FanKey.actual(index)),
      targetRPM: try? readRPM(FanKey.target(index)),
      minRPM: try readRPM(FanKey.minimum(index)),
      maxRPM: try readRPM(FanKey.maximum(index)),
      mode: modeRaw.map(FanMode.init(raw:)),
      modeRaw: modeRaw
    )
  }

  public func hotspot() -> SensorReading? {
    let now = Date()
    if hotSubset.isEmpty || now.timeIntervalSince(lastFullScan) >= fullScanInterval {
      let readings = SensorScanner.read(smc: smc, keys: hotspotKeys).sorted { $0.value > $1.value }
      hotSubset = readings.prefix(hotSubsetSize).map(\.key)
      lastFullScan = now
      return readings.first
    }
    return SensorScanner.hottest(smc: smc, keys: hotSubset)
  }

  public func takeManual(_ indexes: [Int]) throws {
    let format = try requiredModeKeyFormat()
    let pending = indexes.filter { (try? readFan($0).mode) != .manual }
    guard !pending.isEmpty else { return }

    // M1/M2 accept the mode write directly; M3/M4 reject it until Ftst is set.
    if (try? pending.forEach { try writeMode(format, index: $0, value: 1) }) != nil {
      return
    }
    guard hasUnlockKey else {
      throw FanControlError.smc("Firmware rejected manual mode and this Mac has no Ftst unlock key.")
    }

    try writeByte(FanKey.unlock, value: 1)
    let deadline = Date().addingTimeInterval(unlockTimeout)
    var lastError: Error?
    while Date() < deadline {
      do {
        try pending.forEach { try writeMode(format, index: $0, value: 1) }
        return
      } catch {
        lastError = error
        Thread.sleep(forTimeInterval: 0.1)
      }
    }
    throw lastError ?? FanControlError.smc("Timed out enabling manual fan mode.")
  }

  public func writeTarget(fan: Int, rpm: Double) throws {
    let key = FanKey.target(fan)
    try smc.write(key, bytes: encodeRPM(rpm, asLike: smc.read(key)))
  }

  public func releaseAll() throws {
    let format = try requiredModeKeyFormat()
    var firstError: Error?
    for index in 0..<(try fanCount()) {
      do {
        try writeMode(format, index: index, value: 0)
      } catch {
        firstError = firstError ?? error
      }
      if let target = try? smc.read(FanKey.target(index)) {
        try? smc.write(FanKey.target(index), bytes: [UInt8](repeating: 0, count: Int(target.size)))
      }
    }
    if hasUnlockKey {
      do {
        try writeByte(FanKey.unlock, value: 0)
      } catch {
        firstError = firstError ?? error
      }
    }
    if let firstError { throw firstError }
  }

  private func readRPM(_ key: String) throws -> Double {
    let value = try smc.read(key)
    guard let rpm = value.doubleValue else {
      throw FanControlError.smc("Could not decode RPM key \(key) of type \(value.type).")
    }
    return rpm
  }

  private func requiredModeKeyFormat() throws -> String {
    guard let modeKeyFormat else {
      throw FanControlError.smc("Could not find a fan mode key. Tried F0Md and F0md.")
    }
    return modeKeyFormat
  }

  private func writeMode(_ format: String, index: Int, value: UInt8) throws {
    try writeByte(FanKey.format(format, index: index), value: value)
  }

  /// Writes a small unsigned value into a key, right-aligned to the key's size.
  private func writeByte(_ key: String, value: UInt8) throws {
    let size = Int(try smc.read(key).size)
    var bytes = [UInt8](repeating: 0, count: max(size, 1))
    bytes[bytes.count - 1] = value
    try smc.write(key, bytes: bytes)
  }
}

enum FanKey {
  static let count = "FNum"
  static let unlock = "Ftst"
  static let modeUpper = "F%dMd"
  static let modeLower = "F%dmd"

  static func actual(_ index: Int) -> String { "F\(index)Ac" }
  static func target(_ index: Int) -> String { "F\(index)Tg" }
  static func minimum(_ index: Int) -> String { "F\(index)Mn" }
  static func maximum(_ index: Int) -> String { "F\(index)Mx" }

  static func format(_ template: String, index: Int) -> String {
    String(format: template, index)
  }
}
