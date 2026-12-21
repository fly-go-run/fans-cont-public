import Foundation

/// Spots a fan that should be spinning (we hold it and asked for at least its minimum speed) but isn't.
///
/// Two causes look the same from the outside, a fan reading ~0 rpm, but need different answers:
/// - Firmware took control back (the fan's mode is no longer manual). Known on M3/M4, where it parks the
///   fan at 0 rpm and third-party tools lose it. That's not broken hardware: take control again, once.
/// - The mode is still manual (or can't be read) and the fan doesn't spin, or it didn't spin after
///   retaking. Report it as a fault.
///
/// Pure: feed it one `observe` per tick while the agent holds the fans.
public struct FanFaultDetector: Sendable {
  public struct Config: Sendable {
    /// Below this the fan counts as stopped. Idle minimum on M3 Pro is ~1350 rpm.
    public var stalledBelow = 100.0
    /// How long it may stay stopped, counted from when we first asked it to spin, before we act.
    /// Leaves room for the spin-up after an unlock.
    public var dwell: TimeInterval = 10

    public init() {}
  }

  public struct Observation: Equatable, Sendable {
    /// Stalled and no longer in manual mode: the caller should release and apply again.
    public var retake: [Int] = []
    /// All fans currently considered faulty (sorted).
    public var faulty: [Int] = []
    /// Faulty fans that are still not in manual mode after we already retook them: the firmware keeps taking
    /// them back. Retaking again would only fight it, so the caller should hand the fans to macOS and wait.
    public var lostToFirmware: [Int] = []
    public var appeared: [Int] = []
    public var cleared: [Int] = []
  }

  public let config: Config
  private var stalledSince: [Int: Date] = [:]
  private var retaken: Set<Int> = []
  private var faulty: Set<Int> = []

  public init(config: Config = Config()) {
    self.config = config
  }

  public var faultyFans: [Int] { faulty.sorted() }

  /// Call every tick while holding. `targets` is what we last asked for.
  public mutating func observe(now: Date, targets: [FanTarget], fans: [FanState]) -> Observation {
    var retake: [Int] = []
    var nowFaulty = faulty

    for fan in fans {
      guard let target = targets.first(where: { $0.fan == fan.index }), target.rpm >= fan.minRPM else {
        forget(fan.index)
        nowFaulty.remove(fan.index)
        continue
      }
      if fan.actualRPM >= config.stalledBelow {
        forget(fan.index)
        nowFaulty.remove(fan.index)
        continue
      }
      let since = stalledSince[fan.index] ?? now
      stalledSince[fan.index] = since
      guard now.timeIntervalSince(since) >= config.dwell else { continue }

      if let mode = fan.mode, mode != .manual, !retaken.contains(fan.index) {
        // Firmware took the fan back. Try once more before calling it a fault; the clock restarts.
        retaken.insert(fan.index)
        stalledSince[fan.index] = now
        retake.append(fan.index)
      } else {
        nowFaulty.insert(fan.index)
      }
    }

    var observation = finish(nowFaulty, retake: retake)
    observation.lostToFirmware = fans.filter { fan in
      nowFaulty.contains(fan.index) && retaken.contains(fan.index) && fan.mode != nil && fan.mode != .manual
    }.map(\.index).sorted()
    return observation
  }

  /// We no longer hold the fans (released, blocked, off): nothing to judge, so clear everything.
  public mutating func reset() -> Observation {
    stalledSince = [:]
    retaken = []
    return finish([], retake: [])
  }

  private mutating func forget(_ fan: Int) {
    stalledSince[fan] = nil
    retaken.remove(fan)
  }

  private mutating func finish(_ next: Set<Int>, retake: [Int]) -> Observation {
    let appeared = next.subtracting(faulty).sorted()
    let cleared = faulty.subtracting(next).sorted()
    faulty = next
    return Observation(retake: retake, faulty: next.sorted(), appeared: appeared, cleared: cleared)
  }
}
