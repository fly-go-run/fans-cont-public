import CoreGraphics
import Foundation

/// What is under the pointer in the step chart.
public enum RuleChartHit: Equatable, Sendable {
  /// The top edge of step `n`: drags its speed.
  case top(Int)
  /// The left edge of step `n` (the boundary with the step before): drags its temperature.
  case edge(Int)
  /// The filled block of step `n`.
  case body(Int)
  /// Anywhere else: empty chart, or the grey "macOS" area before the first step.
  case blank

  public var segment: Int? {
    switch self {
    case .top(let n), .edge(let n), .body(let n): return n
    case .blank: return nil
    }
  }
}

/// Coordinates of the step chart, y pointing down (as in a flipped view). Temperatures run 40–105°C left to right,
/// speed 0–100 % bottom to top. Pure, so the hit-testing and the drag mapping are tested without a window.
public struct RuleChartGeometry: Equatable, Sendable {
  /// Room around the plot for the axis labels, and above it for the "now" marker.
  public static let left: CGFloat = 34
  public static let top: CGFloat = 26
  public static let right: CGFloat = 10
  public static let bottom: CGFloat = 22
  /// Each way from a line: lines are grabbed within 6 pt, so a target is 12 pt wide.
  public static let slop: CGFloat = 6

  public var size: CGSize

  public init(size: CGSize) {
    self.size = size
  }

  public var plot: CGRect {
    CGRect(
      x: Self.left, y: Self.top, width: max(1, size.width - Self.left - Self.right),
      height: max(1, size.height - Self.top - Self.bottom))
  }

  private var low: Double { Double(RuleSet.temperatureRange.lowerBound) }
  private var span: Double { Double(RuleSet.temperatureRange.upperBound - RuleSet.temperatureRange.lowerBound) }

  public func x(temperature: Double) -> CGFloat {
    plot.minX + CGFloat((temperature - low) / span) * plot.width
  }

  public func temperature(x: CGFloat) -> Double {
    low + Double((x - plot.minX) / plot.width) * span
  }

  public func y(percent: Double) -> CGFloat {
    plot.maxY - CGFloat(percent / 100) * plot.height
  }

  public func percent(y: CGFloat) -> Double {
    Double((plot.maxY - y) / plot.height) * 100
  }

  /// Horizontal extent of step `index`: from its threshold to the next one's (or the right edge).
  public func columns(_ index: Int, in rules: [FanRule]) -> ClosedRange<CGFloat> {
    let start = x(temperature: Double(rules[index].above))
    let end = index + 1 < rules.count ? x(temperature: Double(rules[index + 1].above)) : plot.maxX
    return start...max(start, end)
  }

  /// The step whose columns contain `x`, nil in the grey area before the first one.
  public func column(x: CGFloat, in rules: [FanRule]) -> Int? {
    rules.indices.last { self.x(temperature: Double(rules[$0].above)) <= x }
  }

  /// The block of step `index`.
  public func block(_ index: Int, in rules: [FanRule]) -> CGRect {
    let range = columns(index, in: rules)
    let top = y(percent: Double(rules[index].percent))
    return CGRect(x: range.lowerBound, y: top, width: range.upperBound - range.lowerBound, height: plot.maxY - top)
  }

  /// What is at `point`. Where a top edge and a left edge meet, the top edge wins; where two top edges are close,
  /// the nearer one does.
  public func hit(at point: CGPoint, rules: [FanRule]) -> RuleChartHit {
    let slop = Self.slop
    guard plot.insetBy(dx: -slop, dy: -slop).contains(point) else { return .blank }

    var best: (index: Int, distance: CGFloat, inside: Bool)?
    for index in rules.indices {
      let columns = columns(index, in: rules)
      let distance = abs(point.y - y(percent: Double(rules[index].percent)))
      guard distance <= slop, point.x >= columns.lowerBound - slop, point.x <= columns.upperBound + slop else { continue }
      let inside = point.x >= columns.lowerBound && point.x < columns.upperBound
      if let current = best {
        if distance < current.distance - 0.5 || (abs(distance - current.distance) <= 0.5 && inside && !current.inside) {
          best = (index, distance, inside)
        }
      } else {
        best = (index, distance, inside)
      }
    }
    if let best { return .top(best.index) }

    for index in rules.indices {
      let edge = x(temperature: Double(rules[index].above))
      if abs(point.x - edge) <= slop, point.y >= y(percent: Double(rules[index].percent)) - slop, point.y <= plot.maxY + slop {
        return .edge(index)
      }
    }

    if let index = column(x: point.x, in: rules) {
      let columns = columns(index, in: rules)
      if point.x >= columns.lowerBound, point.x <= columns.upperBound, point.y >= y(percent: Double(rules[index].percent)), point.y <= plot.maxY {
        return .body(index)
      }
    }
    return .blank
  }
}

/// The chart's interaction as a state machine: what a click, a drag, a key press does to the steps and the selection.
/// The view only forwards events and draws `rules`, `selection`, `hover` and `drag`.
///
/// Dragging changes the steps live (the view redraws) and reports `.commit` on release, which is when the caller
/// writes them. A drag keeps the offset between the grab point and the line, so the line doesn't jump under the
/// pointer.
public struct RuleChartState: Equatable, Sendable {
  public enum DragKind: Equatable, Sendable {
    case top
    case edge
  }

  public struct Drag: Equatable, Sendable {
    public var kind: DragKind
    public var index: Int
    /// Line position minus pointer position along the dragged axis, at the moment of grabbing.
    public var offset: CGFloat
    public var start: [FanRule]

    public init(kind: DragKind, index: Int, offset: CGFloat = 0, start: [FanRule] = []) {
      self.kind = kind
      self.index = index
      self.offset = offset
      self.start = start
    }
  }

  public enum Effect: Equatable, Sendable {
    case none
    /// The steps changed for good: validate and write them.
    case commit
    /// Open the exact-input popover for this step.
    case precise(Int)
  }

  public enum Cursor: Equatable, Sendable {
    case arrow
    case leftRight
    case upDown
  }

  public enum Key: Equatable, Sendable {
    case up, down, left, right
    case delete
    case tab, backtab
  }

  public enum KeyResult: Equatable, Sendable {
    /// Not for the chart: the view passes it on (Tab leaves the chart after the last step).
    case ignored
    case handled
    /// Handled, and the steps changed: write them.
    case commit
  }

  public private(set) var editor: RuleEditor
  public var selection: Int?
  public var hover: RuleChartHit?
  public var drag: Drag?
  /// Last pointer position, for the readout beside it.
  public var pointer: CGPoint?

  public init(rules: [FanRule], selection: Int? = nil, hover: RuleChartHit? = nil, drag: Drag? = nil, pointer: CGPoint? = nil) {
    editor = RuleEditor(rules: rules)
    self.selection = selection.flatMap { editor.rules.indices.contains($0) ? $0 : nil }
    self.hover = hover
    self.drag = drag
    self.pointer = pointer
  }

  public var rules: [FanRule] { editor.rules }

  /// New steps from outside (the file, a preset). Ends any drag, drops a selection that no longer exists.
  public mutating func setRules(_ rules: [FanRule]) {
    let next = RuleEditor(rules: rules)
    guard next != editor else { return }
    editor = next
    drag = nil
    if let selection, !editor.rules.indices.contains(selection) { self.selection = nil }
  }

  // MARK: pointer

  public var cursor: Cursor {
    if let drag { return drag.kind == .top ? .upDown : .leftRight }
    switch hover {
    case .top: return .upDown
    case .edge: return .leftRight
    default: return .arrow
    }
  }

  /// The line to draw heavier: the one being dragged, else the one under the pointer.
  public var highlighted: RuleChartHit? {
    if let drag { return drag.kind == .top ? .top(drag.index) : .edge(drag.index) }
    switch hover {
    case .top, .edge: return hover
    default: return nil
    }
  }

  /// The number beside the pointer while a line is being dragged: "58°C" or "40%".
  public var readout: String? {
    guard let drag, editor.rules.indices.contains(drag.index) else { return nil }
    return drag.kind == .top ? "\(editor.rules[drag.index].percent)%" : "\(editor.rules[drag.index].above)°C"
  }

  public mutating func mouseMoved(to point: CGPoint, geometry: RuleChartGeometry) {
    pointer = point
    hover = geometry.hit(at: point, rules: rules)
  }

  public mutating func mouseExited() {
    hover = nil
    pointer = nil
  }

  public mutating func mouseDown(at point: CGPoint, clickCount: Int, geometry: RuleChartGeometry) -> Effect {
    pointer = point
    let hit = geometry.hit(at: point, rules: rules)
    hover = hit
    switch hit {
    case .top(let index), .edge(let index), .body(let index):
      selection = index
      if clickCount >= 2 { return .precise(index) }
      switch hit {
      case .top:
        drag = Drag(kind: .top, index: index, offset: geometry.y(percent: Double(rules[index].percent)) - point.y, start: rules)
      case .edge:
        drag = Drag(kind: .edge, index: index, offset: geometry.x(temperature: Double(rules[index].above)) - point.x, start: rules)
      default:
        break
      }
      return .none
    case .blank:
      guard clickCount >= 2 else {
        selection = nil
        return .none
      }
      // Double-click on empty chart: cut a new step at that temperature (nothing happens when it isn't allowed).
      let temperature = RuleEditor.snapTemperature(geometry.temperature(x: point.x))
      if let index = editor.insert(atTemperature: temperature) {
        selection = index
        return .commit
      }
      return .none
    }
  }

  /// `fine`: Option held, speed snaps to 1 % instead of 5 %.
  public mutating func mouseDragged(to point: CGPoint, fine: Bool, geometry: RuleChartGeometry) {
    pointer = point
    guard let drag else { return }
    switch drag.kind {
    case .edge:
      editor.setThreshold(drag.index, to: RuleEditor.snapTemperature(geometry.temperature(x: point.x + drag.offset)))
    case .top:
      editor.setPercent(drag.index, to: RuleEditor.snapPercent(geometry.percent(y: point.y + drag.offset), fine: fine))
    }
  }

  public mutating func mouseUp(geometry: RuleChartGeometry) -> Effect {
    guard let finished = drag else { return .none }
    drag = nil
    if let pointer { hover = geometry.hit(at: pointer, rules: rules) }
    return finished.start != rules ? .commit : .none
  }

  // MARK: context menu

  /// The step a right-click at `point` means: the one under the pointer, else the one whose columns it is in.
  public func contextSegment(at point: CGPoint, geometry: RuleChartGeometry) -> Int? {
    geometry.hit(at: point, rules: rules).segment ?? geometry.column(x: point.x, in: rules)
  }

  /// "在此添加一档" at `point`: nil when it can't be done there.
  public func insertionTemperature(at point: CGPoint, geometry: RuleChartGeometry) -> Int? {
    let temperature = RuleEditor.snapTemperature(geometry.temperature(x: point.x))
    return editor.insertion(atTemperature: temperature) == nil ? nil : temperature
  }

  public mutating func insert(atTemperature temperature: Int) -> Effect {
    guard let index = editor.insert(atTemperature: temperature) else { return .none }
    selection = index
    return .commit
  }

  public mutating func remove(_ index: Int) -> Effect {
    guard let next = editor.remove(index) else { return .none }
    selection = next
    return .commit
  }

  /// Moves step `index` by whole steps of speed (percent points) and/or temperature (°C), as the accessibility actions do.
  public mutating func adjust(_ index: Int, percent: Int = 0, temperature: Int = 0) -> Effect {
    guard rules.indices.contains(index) else { return .none }
    selection = index
    var changed = false
    if percent != 0 { changed = editor.nudgePercent(index, by: percent) || changed }
    if temperature != 0 { changed = editor.nudgeThreshold(index, by: temperature) || changed }
    return changed ? .commit : .none
  }

  /// Sets what the exact-input popover typed. False (nothing changed) if it breaks a limit.
  public mutating func apply(index: Int, temperature: Int?, percent: Int?) -> Bool {
    editor.apply(index: index, temperature: temperature, percent: percent)
  }

  // MARK: keyboard

  public mutating func select(_ index: Int?) {
    selection = index.flatMap { rules.indices.contains($0) ? $0 : nil }
  }

  /// `option`: speed in 1 % steps instead of 5 %. `shift`: temperature in 5°C steps instead of 1.
  public mutating func key(_ key: Key, option: Bool = false, shift: Bool = false) -> KeyResult {
    switch key {
    case .tab:
      guard let selection else { self.selection = 0; return .handled }
      guard selection + 1 < rules.count else { return .ignored }
      self.selection = selection + 1
      return .handled
    case .backtab:
      guard let selection else { self.selection = rules.count - 1; return .handled }
      guard selection > 0 else { return .ignored }
      self.selection = selection - 1
      return .handled
    case .up, .down, .left, .right, .delete:
      guard let index = selection else { return .ignored }
      switch key {
      case .up: return editor.nudgePercent(index, by: option ? 1 : 5) ? .commit : .handled
      case .down: return editor.nudgePercent(index, by: option ? -1 : -5) ? .commit : .handled
      case .right: return editor.nudgeThreshold(index, by: shift ? 5 : 1) ? .commit : .handled
      case .left: return editor.nudgeThreshold(index, by: shift ? -5 : -1) ? .commit : .handled
      default:
        guard let next = editor.remove(index) else { return .handled }
        selection = next
        return .commit
      }
    }
  }
}
