import Foundation
import IOKit.pwr_mgt
import IOKit.ps

// Power-related signals for the agent and the helper: where the Mac gets its power, and sleep / wake.

// MARK: Power source

/// Where the Mac is drawing power from. A protocol so the agent's logic can be tested without IOKit.
public protocol PowerSourceReading {
  /// true = battery, false = AC (or a UPS), nil = couldn't tell.
  func isOnBattery() -> Bool?
}

/// IOPowerSources. No root needed; a desktop Mac without a battery reports AC.
public struct IOKitPowerSource: PowerSourceReading {
  public init() {}

  public func isOnBattery() -> Bool? {
    guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else { return nil }
    guard let type = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String? else { return nil }
    return type == kIOPSBatteryPowerValue
  }

  /// An internal battery exists: MacBooks, not mini, Studio, iMac or Mac Pro. (`isOnBattery` can't tell:
  /// a desktop reports AC, not nil.)
  public static var hasInternalBattery: Bool {
    guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
      let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef]
    else { return false }
    return sources.contains { source in
      let description = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any]
      return description?[kIOPSTypeKey] as? String == kIOPSInternalBatteryType
    }
  }
}

/// Reads the power source at most every `interval` seconds (the loop ticks every second).
public struct PowerSourcePoller {
  public let interval: TimeInterval
  private let source: PowerSourceReading
  private var last: (at: Date, onBattery: Bool?)?

  public init(source: PowerSourceReading = IOKitPowerSource(), interval: TimeInterval = 5) {
    self.source = source
    self.interval = interval
  }

  /// The latest reading, refreshed if it is older than `interval`. Keeps the last known value when a read fails.
  public mutating func onBattery(now: Date) -> Bool? {
    if let last, now.timeIntervalSince(last.at) >= 0, now.timeIntervalSince(last.at) < interval {
      return last.onBattery
    }
    let value = source.isOnBattery() ?? last?.onBattery
    last = (now, value)
    return value
  }

  /// Read again on the next call, e.g. after waking up (the charger may have been plugged in meanwhile).
  public mutating func invalidate() {
    last = nil
  }
}

// MARK: Sleep and wake

/// The system power messages we care about. IOKit's kIOMessage* values are function-like macros that Swift
/// doesn't import: iokit_common_msg(x) = sys_iokit | sub_iokit_common | x = 0xE0000000 | x.
public enum PowerMessage: Equatable, Sendable {
  /// Someone asked whether the system may sleep. Must be answered with `IOAllowPowerChange`.
  case canSleep
  /// Sleep is happening. Must be answered with `IOAllowPowerChange` (the system waits up to 30 s).
  case willSleep
  /// Powered on again (full or dark wake).
  case didWake

  public init?(raw: UInt32) {
    switch raw {
    case 0xE000_0270: self = .canSleep
    case 0xE000_0280: self = .willSleep
    case 0xE000_0300: self = .didWake
    default: return nil
    }
  }

  /// Whether the message waits for our answer. We never veto sleep, so the answer is always "yes, go ahead".
  public var needsAcknowledgement: Bool {
    self == .canSleep || self == .willSleep
  }
}

/// Registers for system power notifications on `queue` and calls `handler` there.
/// It acknowledges sleep requests itself, right after the handler returns and whatever the handler did,
/// so a client can never hold up sleeping (Macs Fan Control once did: "can't sleep while fans spin").
/// The handler should be quick; slow work must not sit between the notification and the acknowledgement.
public final class SystemPowerObserver {
  private let queue: DispatchQueue
  private let handler: (PowerMessage) -> Void
  private var port: IONotificationPortRef?
  private var notifier: io_object_t = 0
  private var rootPort: io_connect_t = 0

  public init(queue: DispatchQueue, handler: @escaping (PowerMessage) -> Void) {
    self.queue = queue
    self.handler = handler
  }

  /// false if the registration failed (no sleep / wake events will arrive).
  @discardableResult
  public func start() -> Bool {
    let context = Unmanaged.passUnretained(self).toOpaque()
    rootPort = IORegisterForSystemPower(context, &port, { context, _, messageType, argument in
      guard let context else { return }
      let observer = Unmanaged<SystemPowerObserver>.fromOpaque(context).takeUnretainedValue()
      observer.receive(messageType: messageType, argument: argument)
    }, &notifier)
    guard rootPort != 0, let port else { return false }
    IONotificationPortSetDispatchQueue(port, queue)
    return true
  }

  /// Runs on `queue`.
  private func receive(messageType: natural_t, argument: UnsafeMutableRawPointer?) {
    guard let message = PowerMessage(raw: messageType) else { return }
    handler(message)
    if message.needsAcknowledgement {
      IOAllowPowerChange(rootPort, Int(bitPattern: argument))
    }
  }
}

/// Notices that the Mac slept even if the power notification never reached us (or came late): the loop
/// ticks every second, so a much longer gap between ticks means the process was suspended or the Mac slept.
public struct WakeTracker: Sendable {
  public struct Config: Sendable {
    /// A gap between two ticks longer than this counts as a sleep.
    public var gap: TimeInterval = 10
    /// After waking, wait this long for fresh readings before deciding anything.
    public var settle: TimeInterval = 3
    /// A second wake signal this soon after the first one (notification and gap detection both fire) is the same wake.
    public var dedupe: TimeInterval = 5

    public init() {}
  }

  public let config: Config
  private var lastTickEnd: Date?
  private var lastWake: Date?
  public private(set) var settleUntil: Date?

  public init(config: Config = Config()) {
    self.config = config
  }

  /// Call at the start of every tick. Returns the length of the gap if the Mac (probably) just woke from sleep
  /// and nobody has reported it yet; the caller then handles the wake and reports it with `didWake`.
  public func tickStarted(now: Date) -> TimeInterval? {
    guard let end = lastTickEnd else { return nil }
    let gap = now.timeIntervalSince(end)
    return gap > config.gap && !recentlyWoke(now) ? gap : nil
  }

  /// Call at the end of every tick, with the time then (a tick can block for seconds talking to the helper,
  /// and that must not look like a sleep).
  public mutating func tickEnded(now: Date) {
    lastTickEnd = now
  }

  /// Report a wake, from the power notification or from a gap. False if it duplicates one already reported.
  public mutating func didWake(now: Date) -> Bool {
    guard !recentlyWoke(now) else { return false }
    lastWake = now
    settleUntil = now.addingTimeInterval(config.settle)
    return true
  }

  /// Still waiting for fresh readings after a wake.
  public func isSettling(now: Date) -> Bool {
    guard let settleUntil else { return false }
    return now < settleUntil
  }

  private func recentlyWoke(_ now: Date) -> Bool {
    guard let lastWake else { return false }
    return now.timeIntervalSince(lastWake) < config.dedupe
  }
}
