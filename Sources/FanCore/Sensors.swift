import Foundation

public struct SensorReading: Equatable, Sendable {
  public let key: String
  public let type: String
  public let value: Double
  public let unit: String

  public init(key: String, type: String, value: Double, unit: String = "C") {
    self.key = key
    self.type = type
    self.value = value
    self.unit = unit
  }
}

public enum SensorGroup: String, CaseIterable, Sendable {
  case cpu
  case gpu

  /// Apple Silicon die sensors: Tp* (P-cores), Te* (E-cores), TCM* (CPU complex), Tg* (GPU).
  public static func of(key: String) -> SensorGroup? {
    if key.hasPrefix("Tp") || key.hasPrefix("Te") || key.hasPrefix("TCM") { return .cpu }
    if key.hasPrefix("Tg") { return .gpu }
    return nil
  }
}

public enum SensorScanner {
  /// Readings above this are treated as sensor glitches, not real temperatures.
  static let plausibleRange = -30.0...130.0

  public static func temperatureReadings(smc: SMC) throws -> [SensorReading] {
    read(smc: smc, keys: try smc.enumerateKeys(prefix: "T")).sorted { $0.key < $1.key }
  }

  /// Die sensor keys that currently return plausible values. Enumerating all keys is slow,
  /// so callers that poll should compute this once and reuse it.
  public static func hotspotKeys(smc: SMC) -> [String] {
    guard let keys = try? smc.enumerateKeys(prefix: "T") else { return [] }
    return read(smc: smc, keys: keys.filter { SensorGroup.of(key: $0) != nil }).map(\.key)
  }

  public static func hottest(smc: SMC, keys: [String]) -> SensorReading? {
    read(smc: smc, keys: keys).max { $0.value < $1.value }
  }

  public static func hottest(_ readings: [SensorReading], in group: SensorGroup) -> SensorReading? {
    readings.filter { SensorGroup.of(key: $0.key) == group }.max { $0.value < $1.value }
  }

  public static func read(smc: SMC, keys: [String]) -> [SensorReading] {
    keys.compactMap { key in
      guard let value = try? smc.read(key),
        let reading = value.doubleValue,
        isPlausibleTemperature(reading, value: value)
      else {
        return nil
      }
      return SensorReading(key: key, type: value.trimmedType, value: reading)
    }
  }

  private static func isPlausibleTemperature(_ reading: Double, value: SMCValue) -> Bool {
    guard plausibleRange.contains(reading), reading != 0 else {
      return false
    }

    switch value.trimmedType {
    case "sp78", "flt", "fp88":
      return true
    default:
      return value.key.hasPrefix("T") && value.size >= 2
    }
  }
}

public enum HardwareInfo {
  public static var architecture: String {
    #if arch(arm64)
      return "arm64"
    #elseif arch(x86_64)
      return "x86_64"
    #else
      return "unknown"
    #endif
  }

  public static var model: String {
    var size = 0
    sysctlbyname("hw.model", nil, &size, nil, 0)
    var buffer = [CChar](repeating: 0, count: size)
    sysctlbyname("hw.model", &buffer, &size, nil, 0)
    let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
    return String(decoding: bytes, as: UTF8.self)
  }
}
