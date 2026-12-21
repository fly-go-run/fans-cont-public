import Foundation

/// Synchronous XPC client for the root helper. Fine for the CLI; the app will wrap it off the main thread.
public final class HelperClient {
  public enum ClientError: LocalizedError {
    case unavailable(String)
    case timeout
    case badResponse

    public var errorDescription: String? {
      switch self {
      case .unavailable(let message):
        let reason = message.hasSuffix(".") ? String(message.dropLast()) : message
        return "Helper unavailable: \(reason). Check it is installed (`fan install`), and that this is the signed `fan` from FansCont.app."
      case .timeout:
        return "Helper did not answer in time."
      case .badResponse:
        return "Helper sent an unreadable response."
      }
    }
  }

  private let client: String

  public init(client: String) {
    self.client = client
  }

  public func status(timeout: TimeInterval = 3) throws -> HelperResponse {
    try send(HelperRequest(op: .status, client: client), timeout: timeout)
  }

  public func apply(_ targets: [FanTarget], ttl: TimeInterval) throws -> HelperResponse {
    // Unlocking can take ~10s on M3/M4, so allow more than that.
    try send(HelperRequest(op: .apply, targets: targets, ttlSeconds: ttl, client: client), timeout: 20)
  }

  public func release(onlyIfOwner: Bool? = nil) throws -> HelperResponse {
    try send(HelperRequest(op: .release, client: client, onlyIfOwner: onlyIfOwner), timeout: 10)
  }

  public func shutdown() throws -> HelperResponse {
    try send(HelperRequest(op: .shutdown, client: client), timeout: 10)
  }

  public func send(_ request: HelperRequest, timeout: TimeInterval) throws -> HelperResponse {
    let connection = NSXPCConnection(machServiceName: Identity.helperMachService, options: .privileged)
    connection.remoteObjectInterface = NSXPCInterface(with: FanHelperXPC.self)
    connection.setCodeSigningRequirement(Identity.helperRequirement)
    connection.resume()
    defer { connection.invalidate() }

    let box = ResultBox()
    let proxy = connection.remoteObjectProxyWithErrorHandler { error in
      box.finish(.failure(ClientError.unavailable(error.localizedDescription)))
    }
    guard let helper = proxy as? FanHelperXPC else {
      throw ClientError.unavailable("unexpected proxy type")
    }

    helper.send(try IPCCoding.encoder().encode(request)) { data in
      box.finish(.success(data))
    }

    guard box.semaphore.wait(timeout: .now() + timeout) == .success, let result = box.result else {
      throw ClientError.timeout
    }
    let data = try result.get()
    guard let response = try? IPCCoding.decoder().decode(HelperResponse.self, from: data) else {
      throw ClientError.badResponse
    }
    return response
  }
}

private final class ResultBox: @unchecked Sendable {
  let semaphore = DispatchSemaphore(value: 0)
  private let lock = NSLock()
  private var stored: Result<Data, Error>?

  var result: Result<Data, Error>? {
    lock.withLock { stored }
  }

  func finish(_ result: Result<Data, Error>) {
    let first = lock.withLock {
      guard stored == nil else { return false }
      stored = result
      return true
    }
    if first {
      semaphore.signal()
    }
  }
}
