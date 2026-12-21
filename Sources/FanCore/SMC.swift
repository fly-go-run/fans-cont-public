import CSMC
import Foundation

public enum FanControlError: LocalizedError, Equatable {
  case invalidKey(String)
  case smc(String)
  case fanNotFound(Int)
  case noFans
  case invalid(String)

  public var errorDescription: String? {
    switch self {
    case .invalidKey(let key):
      return "Invalid SMC key '\(key)'. Keys must be exactly 4 bytes."
    case .smc(let message):
      return message
    case .fanNotFound(let index):
      return "Fan \(index) was not found."
    case .noFans:
      return "No fans were found on this Mac."
    case .invalid(let message):
      return message
    }
  }
}

public struct SMCValue: Equatable {
  public let key: String
  public let type: String
  public let size: UInt32
  public let bytes: [UInt8]

  public init(key: String, type: String, size: UInt32, bytes: [UInt8]) {
    self.key = key
    self.type = type
    self.size = size
    self.bytes = bytes
  }

  public var trimmedType: String {
    type.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  public var hex: String {
    bytes.map { String(format: "%02x", $0) }.joined()
  }

  public var decodedDescription: String {
    if let doubleValue {
      return String(format: "%.2f", doubleValue)
    }
    return "0x\(hex)"
  }

  public var doubleValue: Double? {
    switch trimmedType {
    case "flt":
      guard bytes.count >= 4 else { return nil }
      let value = bytes.withUnsafeBytes { rawBuffer in
        rawBuffer.loadUnaligned(as: Float.self)
      }
      return Double(value)
    case "fpe2":
      guard let raw = uint16BE else { return nil }
      return Double(raw) / 4.0
    case "sp78":
      guard bytes.count >= 2 else { return nil }
      let raw = bytes.withUnsafeBytes { rawBuffer in
        Int16(bigEndian: rawBuffer.loadUnaligned(as: Int16.self))
      }
      return Double(raw) / 256.0
    case "fp88":
      guard let raw = uint16BE else { return nil }
      return Double(raw) / 256.0
    case "ui8":
      return bytes.first.map(Double.init)
    case "ui16":
      return uint16BE.map(Double.init)
    case "ui32":
      return uint32BE.map(Double.init)
    default:
      if key.hasPrefix("T"), bytes.count >= 2, let raw = uint16BE {
        return Double(raw) / 256.0
      }
      return nil
    }
  }

  public var uintValue: UInt32? {
    switch trimmedType {
    case "ui8":
      return bytes.first.map(UInt32.init)
    case "ui16":
      return uint16BE.map(UInt32.init)
    case "ui32":
      return uint32BE
    default:
      return doubleValue.map { UInt32(max(0, $0.rounded())) }
    }
  }

  private var uint16BE: UInt16? {
    guard bytes.count >= 2 else { return nil }
    return bytes.withUnsafeBytes { rawBuffer in
      UInt16(bigEndian: rawBuffer.loadUnaligned(as: UInt16.self))
    }
  }

  private var uint32BE: UInt32? {
    guard bytes.count >= 4 else { return nil }
    return bytes.withUnsafeBytes { rawBuffer in
      UInt32(bigEndian: rawBuffer.loadUnaligned(as: UInt32.self))
    }
  }
}

public final class SMC {
  public init() throws {
    var error = CSMCError()
    let status = csmc_open(&error)
    guard status == CSMC_STATUS_OK else {
      throw FanControlError.smc(Self.errorMessage(error))
    }
  }

  deinit {
    csmc_close()
  }

  public func read(_ key: String) throws -> SMCValue {
    guard key.utf8.count == 4 else {
      throw FanControlError.invalidKey(key)
    }

    var value = CSMCValue()
    var error = CSMCError()
    let status = key.withCString { cKey in
      csmc_read_key(cKey, &value, &error)
    }

    guard status == CSMC_STATUS_OK else {
      throw FanControlError.smc(Self.errorMessage(error))
    }

    return SMCValue(
      key: string(fromCStringTuple: value.key),
      type: string(fromCStringTuple: value.type),
      size: value.size,
      bytes: bytes(fromTuple: value.bytes, count: Int(value.size))
    )
  }

  public func exists(_ key: String) -> Bool {
    (try? read(key)) != nil
  }

  public func write(_ key: String, bytes: [UInt8]) throws {
    guard key.utf8.count == 4 else {
      throw FanControlError.invalidKey(key)
    }
    guard !bytes.isEmpty else {
      throw FanControlError.smc("Cannot write an empty SMC value.")
    }

    var mutableBytes = bytes
    var error = CSMCError()
    let status = key.withCString { cKey in
      mutableBytes.withUnsafeMutableBufferPointer { buffer in
        csmc_write_key(cKey, buffer.baseAddress, UInt32(buffer.count), &error)
      }
    }

    guard status == CSMC_STATUS_OK else {
      throw FanControlError.smc(Self.errorMessage(error))
    }
  }

  public func keyCount() throws -> UInt32 {
    var count: UInt32 = 0
    var error = CSMCError()
    let status = csmc_key_count(&count, &error)
    guard status == CSMC_STATUS_OK else {
      throw FanControlError.smc(Self.errorMessage(error))
    }
    return count
  }

  public func key(at index: UInt32) throws -> String {
    var output = (CChar(0), CChar(0), CChar(0), CChar(0), CChar(0))
    var error = CSMCError()
    let status = withUnsafeMutableBytes(of: &output) { rawBuffer in
      rawBuffer.baseAddress!.assumingMemoryBound(to: CChar.self).withMemoryRebound(
        to: CChar.self,
        capacity: 5
      ) { pointer in
        csmc_key_at_index(index, pointer, &error)
      }
    }
    guard status == CSMC_STATUS_OK else {
      throw FanControlError.smc(Self.errorMessage(error))
    }
    return string(fromCStringTuple: output)
  }

  public func enumerateKeys(prefix: String? = nil) throws -> [String] {
    let count = try keyCount()
    var keys: [String] = []
    keys.reserveCapacity(Int(count))

    for index in 0..<count {
      guard let key = try? key(at: index) else {
        continue
      }
      if let prefix, !key.hasPrefix(prefix) {
        continue
      }
      keys.append(key)
    }

    return keys
  }

  private static func errorMessage(_ error: CSMCError) -> String {
    let message = string(fromCStringTuple: error.message)
    if message.isEmpty {
      return "SMC operation failed with status \(error.status)."
    }
    return message
  }
}

public func encodeRPM(_ rpm: Double, asLike value: SMCValue) -> [UInt8] {
  if value.size == 4 || value.trimmedType == "flt" {
    var floatValue = Float(rpm)
    return withUnsafeBytes(of: &floatValue) { rawBuffer in
      Array(rawBuffer)
    }
  }

  let clamped = max(0, min(Double(UInt16.max), rpm * 4.0))
  var fixed = UInt16(clamped.rounded()).bigEndian
  return withUnsafeBytes(of: &fixed) { rawBuffer in
    Array(rawBuffer.prefix(Int(value.size)))
  }
}

func string<T>(fromCStringTuple tuple: T) -> String {
  withUnsafeBytes(of: tuple) { rawBuffer in
    let bytes = Array(rawBuffer)
    let end = bytes.firstIndex(of: 0) ?? bytes.count
    return String(bytes: bytes[..<end], encoding: .ascii) ?? ""
  }
}

func bytes<T>(fromTuple tuple: T, count: Int) -> [UInt8] {
  withUnsafeBytes(of: tuple) { rawBuffer in
    Array(rawBuffer.prefix(count))
  }
}
