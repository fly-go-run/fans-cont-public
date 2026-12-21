import Foundation

/// XPC surface of the helper. Requests and responses are JSON so every client
/// (CLI, app, later the agent and MCP server) shares one versionable schema.
@objc public protocol FanHelperXPC {
  func send(_ request: Data, reply: @escaping @Sendable (Data) -> Void)
}

public struct FanTarget: Codable, Equatable, Sendable {
  public let fan: Int
  public let rpm: Double

  public init(fan: Int, rpm: Double) {
    self.fan = fan
    self.rpm = rpm
  }
}

public struct HelperRequest: Codable, Equatable, Sendable {
  public enum Op: String, Codable, Sendable {
    /// Take manual control (or renew it) with the given targets for `ttlSeconds`.
    case apply
    /// Hand every fan back to the system.
    case release
    case status
    /// Release and exit, so launchd starts the new binary next time.
    case shutdown
  }

  public let op: Op
  public let targets: [FanTarget]?
  public let ttlSeconds: Double?
  public let client: String?
  /// `release` only: let go only if the lease is the requester's own (checked and released in one step in the helper).
  /// Absent = as before. See `LeasePolicy`.
  public let onlyIfOwner: Bool?

  public init(
    op: Op, targets: [FanTarget]? = nil, ttlSeconds: Double? = nil, client: String? = nil, onlyIfOwner: Bool? = nil
  ) {
    self.op = op
    self.targets = targets
    self.ttlSeconds = ttlSeconds
    self.client = client
    self.onlyIfOwner = onlyIfOwner
  }
}

public struct Lease: Codable, Equatable, Sendable {
  public let client: String
  public let targets: [FanTarget]
  public let acquiredAt: Date
  public let expiresAt: Date
}

public struct ReleaseEvent: Codable, Equatable, Sendable {
  public enum Reason: String, Codable, Sendable {
    case requested
    case expired
    /// Hotspot crossed the hard limit.
    case protection
    case sleep
    /// Firmware or another program took the fans back.
    case reclaimed
    case terminated
    /// Found our marker on startup (the previous helper died while holding the fans), or found fans
    /// still in manual mode with no lease after waking up.
    case recovered
    /// Taking manual control failed partway; whatever was done got undone.
    case failed
  }

  public let reason: Reason
  public let at: Date
  public let detail: String?
}

public struct HelperResponse: Codable, Equatable, Sendable {
  public let ok: Bool
  public let error: String?
  public let lease: Lease?
  public let cooldownUntil: Date?
  public let lastRelease: ReleaseEvent?
  public let hotLimit: Double
  public let version: String

  public init(
    ok: Bool,
    error: String?,
    lease: Lease?,
    cooldownUntil: Date?,
    lastRelease: ReleaseEvent?,
    hotLimit: Double,
    version: String
  ) {
    self.ok = ok
    self.error = error
    self.lease = lease
    self.cooldownUntil = cooldownUntil
    self.lastRelease = lastRelease
    self.hotLimit = hotLimit
    self.version = version
  }
}

public enum IPCCoding {
  public static func encoder() -> JSONEncoder {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    encoder.outputFormatting = [.sortedKeys]
    return encoder
  }

  public static func decoder() -> JSONDecoder {
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    return decoder
  }
}
