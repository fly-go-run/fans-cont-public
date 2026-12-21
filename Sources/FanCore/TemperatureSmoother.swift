import Foundation

/// The same EWMA the agent's Controller applies to the control temperature, for readings the app takes itself
/// (popup open while the agent isn't publishing a temperature), so both show the same kind of number.
public struct TemperatureSmoother: Sendable {
  /// Time constant in seconds.
  public let timeConstant: Double
  /// A gap longer than this (popup was closed) starts over from the raw reading instead of creeping from a stale value.
  public let resetAfter: TimeInterval
  private var last: (value: Double, at: Date)?

  public init(timeConstant: Double = Tuning().smoothing, resetAfter: TimeInterval = 30) {
    self.timeConstant = timeConstant
    self.resetAfter = resetAfter
  }

  /// Feed a raw reading, get the smoothed value. Alpha follows the real time since the previous reading.
  public mutating func add(_ raw: Double, at time: Date) -> Double {
    let value: Double
    if let last, time > last.at, time.timeIntervalSince(last.at) <= resetAfter {
      let alpha = 1 - exp(-time.timeIntervalSince(last.at) / timeConstant)
      value = last.value + alpha * (raw - last.value)
    } else {
      value = raw
    }
    last = (value, time)
    return value
  }
}
