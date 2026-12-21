import AppKit
import FanCore
import SwiftUI

/// The step chart of the custom rules: temperature across, fan speed up. An AppKit view, because it needs what AppKit
/// does best: tracking-area hover cursors, drags that keep receiving events outside the view, a per-point context menu,
/// key handling with Tab between steps, and real accessibility elements.
///
/// All behaviour lives in `RuleChartState` (FanCore, tested); this view draws it and forwards events.
@MainActor
final class RuleChartView: NSView, NSPopoverDelegate {
  var state = RuleChartState(rules: RulePresets.balanced.rules) {
    didSet {
      guard state != oldValue else { return }
      needsDisplay = true
      if state.rules.count != oldValue.rules.count {
        NSAccessibility.post(element: self, notification: .layoutChanged)
      }
    }
  }
  /// The "now" marker: the smoothed temperature, and the speed the agent is running (nil = macOS).
  var nowTemperature: Double? {
    didSet { if nowTemperature != oldValue { needsDisplay = true } }
  }
  var nowRulePercent: Int? {
    didSet { if nowRulePercent != oldValue { needsDisplay = true } }
  }
  var canPreview = false

  /// While a line is dragged: every change, for redrawing the settings (nothing is written).
  var onLiveChange: ([FanRule]) -> Void = { _ in }
  /// A change that is done (drag released, key press, add, delete, typed numbers): validate and write.
  var onCommit: ([FanRule]) -> Void = { _ in }
  var onSelect: (Int?) -> Void = { _ in }
  var onPreview: (Int) -> Void = { _ in }

  private var popover: NSPopover?
  private var trackingArea: NSTrackingArea?

  override var isFlipped: Bool { true }
  override var acceptsFirstResponder: Bool { true }
  override var focusRingType: NSFocusRingType {
    get { .exterior }
    set {}
  }
  override var focusRingMaskBounds: NSRect { bounds }
  override func drawFocusRingMask() { NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill() }

  override init(frame: NSRect) {
    super.init(frame: frame)
    setAccessibilityElement(true)
    setAccessibilityRole(.group)
    setAccessibilityLabel("温度与风扇转速的台阶图")
  }

  @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

  private var geometry: RuleChartGeometry { RuleChartGeometry(size: bounds.size) }

  // MARK: drawing

  private var accent: NSColor { .controlAccentColor }

  private var isDark: Bool {
    effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
  }

  /// Where text sits that the red "now" line and the drag readout keep clear of.
  private struct Labels {
    var frames: [CGRect] = []
    var percent: [Int: (text: NSAttributedString, origin: CGPoint)] = [:]
    var grey: (text: NSAttributedString, origin: CGPoint)?
  }

  override func draw(_ dirtyRect: NSRect) {
    let g = geometry
    let plot = g.plot
    let rules = state.rules
    let labels = layoutLabels(g)

    drawGrid(g)

    // Before the first step the fans are with macOS, which may stop them.
    let firstX = g.x(temperature: Double(rules[0].above))
    if firstX > plot.minX + 1 {
      let grey = CGRect(x: plot.minX, y: plot.minY, width: firstX - plot.minX, height: plot.height)
      NSColor.labelColor.withAlphaComponent(isDark ? 0.08 : 0.055).setFill()
      grey.fill()
    }
    if let label = labels.grey { label.text.draw(at: label.origin) }

    // Blocks: a faint fill of the accent colour under an accent outline.
    for index in rules.indices {
      let block = g.block(index, in: rules)
      accent.withAlphaComponent(state.selection == index ? (isDark ? 0.45 : 0.28) : (isDark ? 0.26 : 0.17)).setFill()
      block.fill()
    }
    for index in rules.indices where state.selection != index {
      stroke(g.block(index, in: rules), width: 1.25)
    }
    if let selected = state.selection, rules.indices.contains(selected) {
      stroke(g.block(selected, in: rules), width: 2.5)
    }
    if let line = state.highlighted {
      drawHighlight(line, g: g)
    }
    drawNowLine(g, avoiding: labels.frames)
    for index in rules.indices {
      drawGrabber(index, g: g)
    }
    for index in rules.indices {
      if let label = labels.percent[index] { label.text.draw(at: label.origin) }
    }
    drawNowLabel(g)
    drawReadout(g, avoiding: labels.frames)
  }

  /// Every text inside the chart, with where it goes. Pure layout, drawn and avoided from the same numbers.
  private func layoutLabels(_ g: RuleChartGeometry) -> Labels {
    var labels = Labels()
    let rules = state.rules
    let plot = g.plot

    let firstX = g.x(temperature: Double(rules[0].above))
    let greyWidth = firstX - plot.minX
    let greyText = NSAttributedString(
      string: "交给 macOS", attributes: [.font: NSFont.systemFont(ofSize: 10), .foregroundColor: NSColor.secondaryLabelColor])
    let greySize = greyText.size()
    // Not while the temperature is in the grey area: the red marker's label already says it.
    let inGrey = nowTemperature.map { $0 < Double(rules[0].above) } ?? false
    if greyWidth >= greySize.width + 12, !inGrey {
      // Between the 50 % and 100 % lines, clear of both.
      let origin = CGPoint(x: plot.minX + greyWidth / 2 - greySize.width / 2, y: g.y(percent: 75) - greySize.height / 2)
      labels.grey = (greyText, origin)
      labels.frames.append(CGRect(origin: origin, size: greySize))
    }

    let hovered = state.hover?.segment
    for index in rules.indices {
      let block = g.block(index, in: rules)
      let dragging = state.drag.map { $0.index == index } ?? false
      // The dragged line's own value is in the readout; hide the label that would sit under it.
      if dragging, state.drag?.kind == .top { continue }
      let emphasised = state.selection == index || state.highlighted?.segment == index || hovered == index
      let text = NSAttributedString(
        string: "\(rules[index].percent)%",
        attributes: [
          .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: emphasised ? .semibold : .medium),
          .foregroundColor: NSColor.labelColor,
        ])
      let size = text.size()
      // Too narrow for the label: it shows only for the step under the pointer or selected.
      guard emphasised || block.width >= size.width + 4 else { continue }
      let inside = block.height >= size.height + 8
      let y = inside ? block.minY + 5 : block.minY - size.height - 3
      var x = block.midX - size.width / 2
      x = min(max(x, plot.minX), plot.maxX - size.width)
      // While its left edge is dragged the label steps aside.
      if dragging, state.drag?.kind == .edge { x = max(x, block.minX + 4 + 2) }
      let origin = CGPoint(x: x, y: y)
      labels.percent[index] = (text, origin)
      labels.frames.append(CGRect(origin: origin, size: size))
    }
    return labels
  }

  private func drawGrid(_ g: RuleChartGeometry) {
    let plot = g.plot
    let rules = state.rules
    let font = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .regular)
    let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.secondaryLabelColor]

    // 0, 50 and 100 % as faint lines, only where no step covers them.
    NSGraphicsContext.saveGraphicsState()
    let clip = NSBezierPath(rect: bounds)
    for index in rules.indices { clip.appendRect(g.block(index, in: rules)) }
    clip.windingRule = .evenOdd
    clip.addClip()
    NSColor.labelColor.withAlphaComponent(isDark ? 0.10 : 0.06).setStroke()
    for percent in [50, 100] {
      let y = g.y(percent: Double(percent)).rounded() + 0.5
      let line = NSBezierPath()
      line.move(to: CGPoint(x: plot.minX, y: y))
      line.line(to: CGPoint(x: plot.maxX, y: y))
      line.lineWidth = 1
      line.stroke()
    }
    NSGraphicsContext.restoreGraphicsState()
    let axis = NSBezierPath()
    let baseline = g.y(percent: 0).rounded() + 0.5
    axis.move(to: CGPoint(x: plot.minX, y: baseline))
    axis.line(to: CGPoint(x: plot.maxX, y: baseline))
    axis.lineWidth = 1
    NSColor.labelColor.withAlphaComponent(isDark ? 0.10 : 0.06).setStroke()
    axis.stroke()

    for percent in [0, 50, 100] {
      let y = g.y(percent: Double(percent)).rounded() + 0.5
      let label = NSAttributedString(string: "\(percent)%", attributes: attributes)
      let size = label.size()
      label.draw(at: CGPoint(x: plot.minX - 6 - size.width, y: y - size.height / 2))
    }
    NSColor.labelColor.withAlphaComponent(isDark ? 0.25 : 0.2).setStroke()
    // A tick every 10°C with its number, and a bare one at the right end (105).
    for temperature in Array(stride(from: 40, through: 100, by: 10)) + [105] {
      let x = g.x(temperature: Double(temperature)).rounded() + 0.5
      let tick = NSBezierPath()
      tick.move(to: CGPoint(x: x, y: plot.maxY))
      tick.line(to: CGPoint(x: x, y: plot.maxY + 3))
      tick.lineWidth = 1
      tick.stroke()
    }
    for temperature in stride(from: 40, through: 100, by: 10) {
      let x = g.x(temperature: Double(temperature)).rounded() + 0.5
      let label = NSAttributedString(string: "\(temperature)°", attributes: attributes)
      let size = label.size()
      label.draw(at: CGPoint(x: x - size.width / 2, y: plot.maxY + 5))
    }
  }

  /// Left edge, top edge and right edge of a block (not the bottom, which is the axis).
  private func stroke(_ block: CGRect, width: CGFloat) {
    accent.setStroke()
    let path = NSBezierPath()
    path.move(to: CGPoint(x: block.minX, y: block.maxY))
    path.line(to: CGPoint(x: block.minX, y: block.minY))
    path.line(to: CGPoint(x: block.maxX, y: block.minY))
    path.line(to: CGPoint(x: block.maxX, y: block.maxY))
    path.lineWidth = width
    path.lineJoinStyle = .miter
    path.stroke()
  }

  private func drawHighlight(_ line: RuleChartHit, g: RuleChartGeometry) {
    let rules = state.rules
    let path = NSBezierPath()
    switch line {
    case .top(let index) where rules.indices.contains(index):
      let block = g.block(index, in: rules)
      path.move(to: CGPoint(x: block.minX, y: block.minY))
      path.line(to: CGPoint(x: block.maxX, y: block.minY))
    case .edge(let index) where rules.indices.contains(index):
      let block = g.block(index, in: rules)
      path.move(to: CGPoint(x: block.minX, y: block.maxY))
      path.line(to: CGPoint(x: block.minX, y: block.minY))
    default:
      return
    }
    accent.setStroke()
    path.lineWidth = 4
    path.lineCapStyle = .round
    path.stroke()
  }

  /// A small handle in the middle of each top edge: this is what can be dragged.
  private func drawGrabber(_ index: Int, g: RuleChartGeometry) {
    let block = g.block(index, in: state.rules)
    let width = min(14, max(6, block.width - 6))
    let rect = CGRect(x: block.midX - width / 2, y: block.minY - 1.5, width: width, height: 3)
    accent.setFill()
    NSBezierPath(roundedRect: rect, xRadius: 1.5, yRadius: 1.5).fill()
  }

  /// The marker's x: the temperature kept inside the chart.
  private func nowX(_ g: RuleChartGeometry) -> CGFloat? {
    guard let temperature = nowTemperature else { return nil }
    return g.x(temperature: min(Double(RuleSet.temperatureRange.upperBound), max(Double(RuleSet.temperatureRange.lowerBound), temperature)))
  }

  /// The red line stops short of every label it would run through (2 pt clear all round).
  private func drawNowLine(_ g: RuleChartGeometry, avoiding frames: [CGRect]) {
    guard let x = nowX(g) else { return }
    let gaps = frames
      .map { $0.insetBy(dx: -2, dy: -2) }
      .filter { $0.minX <= x && x <= $0.maxX }
      .map { ($0.minY, $0.maxY) }
      .sorted { $0.0 < $1.0 }
    var pieces: [(CGFloat, CGFloat)] = []
    var cursor = g.plot.minY
    for gap in gaps {
      if gap.0 > cursor { pieces.append((cursor, min(gap.0, g.plot.maxY))) }
      cursor = max(cursor, gap.1)
    }
    if cursor < g.plot.maxY { pieces.append((cursor, g.plot.maxY)) }
    NSColor.systemRed.setStroke()
    let line = NSBezierPath()
    for piece in pieces where piece.1 > piece.0 {
      line.move(to: CGPoint(x: x, y: piece.0))
      line.line(to: CGPoint(x: x, y: piece.1))
    }
    line.lineWidth = 1.5
    line.stroke()
  }

  private func drawNowLabel(_ g: RuleChartGeometry) {
    guard let x = nowX(g), let label = RuleChartText.nowLabel(temperature: nowTemperature, rulePercent: nowRulePercent) else {
      return
    }
    let plot = g.plot
    NSColor.systemRed.setFill()
    let triangle = NSBezierPath()
    triangle.move(to: CGPoint(x: x - 4, y: plot.minY - 8))
    triangle.line(to: CGPoint(x: x + 4, y: plot.minY - 8))
    triangle.line(to: CGPoint(x: x, y: plot.minY))
    triangle.close()
    triangle.fill()

    let text = NSAttributedString(
      string: label,
      attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium), .foregroundColor: NSColor.labelColor])
    let size = text.size()
    let textX = min(max(x - size.width / 2, 0), bounds.width - size.width)
    text.draw(at: CGPoint(x: textX, y: plot.minY - 8 - size.height - 1))
  }

  /// The value beside the pointer while a line is dragged, moved up out of the way of any label under it.
  private func drawReadout(_ g: RuleChartGeometry, avoiding frames: [CGRect]) {
    guard let readout = state.readout, let pointer = state.pointer else { return }
    let text = NSAttributedString(
      string: readout,
      attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .semibold), .foregroundColor: NSColor.labelColor])
    let size = text.size()
    let box = CGSize(width: size.width + 12, height: size.height + 6)
    var origin = CGPoint(x: pointer.x + 12, y: pointer.y - box.height - 8)
    if origin.x + box.width > bounds.width { origin.x = pointer.x - 12 - box.width }
    origin.x = max(0, origin.x)
    origin.y = max(0, origin.y)
    var rect = CGRect(origin: origin, size: box)
    // Up until clear of the labels (and the "now" label row); if the top is reached first, stay there.
    let avoid = frames + [CGRect(x: 0, y: 0, width: bounds.width, height: 0)]
    while rect.minY > 0, avoid.contains(where: { $0.insetBy(dx: -3, dy: -3).intersects(rect) }) {
      rect.origin.y = max(0, rect.origin.y - 4)
    }
    let pill = NSBezierPath(roundedRect: rect, xRadius: 5, yRadius: 5)
    NSColor.windowBackgroundColor.setFill()
    pill.fill()
    NSColor.separatorColor.setStroke()
    pill.lineWidth = 1
    pill.stroke()
    text.draw(at: CGPoint(x: rect.minX + 6, y: rect.minY + 3))
  }

  // MARK: mouse

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let trackingArea { removeTrackingArea(trackingArea) }
    let area = NSTrackingArea(
      rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .cursorUpdate, .activeInKeyWindow, .inVisibleRect],
      owner: self, userInfo: nil)
    addTrackingArea(area)
    trackingArea = area
  }

  private func point(_ event: NSEvent) -> CGPoint { convert(event.locationInWindow, from: nil) }

  override func mouseMoved(with event: NSEvent) {
    state.mouseMoved(to: point(event), geometry: geometry)
    applyCursor()
  }

  override func mouseExited(with event: NSEvent) {
    state.mouseExited()
    NSCursor.arrow.set()
  }

  override func cursorUpdate(with event: NSEvent) {
    state.mouseMoved(to: point(event), geometry: geometry)
    applyCursor()
  }

  private func applyCursor() {
    switch state.cursor {
    case .arrow: NSCursor.arrow.set()
    case .leftRight: NSCursor.resizeLeftRight.set()
    case .upDown: NSCursor.resizeUpDown.set()
    }
  }

  override func mouseDown(with event: NSEvent) {
    window?.makeFirstResponder(self)
    popover?.close()
    let before = state.selection
    let rulesBefore = state.rules
    let effect = state.mouseDown(at: point(event), clickCount: event.clickCount, geometry: geometry)
    applyCursor()
    finish(effect, selectionBefore: before, rulesBefore: rulesBefore)
  }

  override func mouseDragged(with event: NSEvent) {
    guard state.drag != nil else { return }
    let before = state.rules
    state.mouseDragged(to: point(event), fine: event.modifierFlags.contains(.option), geometry: geometry)
    if state.rules != before { onLiveChange(state.rules) }
    applyCursor()
  }

  override func mouseUp(with event: NSEvent) {
    let effect = state.mouseUp(geometry: geometry)
    applyCursor()
    finish(effect, selectionBefore: state.selection, rulesBefore: state.rules)
  }

  /// Reports what an event did: the selection if it changed, and what the effect asks for.
  private func finish(_ effect: RuleChartState.Effect, selectionBefore: Int?, rulesBefore: [FanRule]) {
    if state.selection != selectionBefore { onSelect(state.selection) }
    switch effect {
    case .none:
      break
    case .commit:
      onLiveChange(state.rules)
      onCommit(state.rules)
    case .precise(let index):
      showPrecise(index)
    }
  }

  // MARK: context menu

  override func menu(for event: NSEvent) -> NSMenu? {
    let location = point(event)
    let menu = NSMenu()
    if let temperature = state.insertionTemperature(at: location, geometry: geometry) {
      let item = NSMenuItem(title: "在此添加一档", action: #selector(addStep(_:)), keyEquivalent: "")
      item.target = self
      item.representedObject = temperature
      menu.addItem(item)
    }
    if state.editor.canRemove, let index = state.contextSegment(at: location, geometry: geometry) {
      let item = NSMenuItem(title: "删除这一档", action: #selector(removeStep(_:)), keyEquivalent: "")
      item.target = self
      item.representedObject = index
      menu.addItem(item)
    }
    return menu.items.isEmpty ? nil : menu
  }

  @objc private func addStep(_ sender: NSMenuItem) {
    guard let temperature = sender.representedObject as? Int else { return }
    let before = state.selection
    let effect = state.insert(atTemperature: temperature)
    finish(effect, selectionBefore: before, rulesBefore: state.rules)
  }

  @objc private func removeStep(_ sender: NSMenuItem) {
    guard let index = sender.representedObject as? Int else { return }
    let before = state.selection
    let effect = state.remove(index)
    finish(effect, selectionBefore: before, rulesBefore: state.rules)
  }

  // MARK: keyboard

  override func becomeFirstResponder() -> Bool {
    let accepted = super.becomeFirstResponder()
    // Tabbing in lands on a step, so the arrows have something to move.
    if accepted, state.selection == nil, let window {
      switch window.keyViewSelectionDirection {
      case .selectingNext: select(0)
      case .selectingPrevious: select(state.rules.count - 1)
      default: break
      }
    }
    return accepted
  }

  private func select(_ index: Int) {
    let before = state.selection
    state.select(index)
    if state.selection != before { onSelect(state.selection) }
  }

  override func keyDown(with event: NSEvent) {
    let key: RuleChartState.Key?
    switch event.keyCode {
    case 126: key = .up
    case 125: key = .down
    case 123: key = .left
    case 124: key = .right
    case 51, 117: key = .delete
    case 48: key = event.modifierFlags.contains(.shift) ? .backtab : .tab
    default: key = nil
    }
    guard let key else {
      super.keyDown(with: event)
      return
    }
    let before = state.selection
    let result = state.key(
      key, option: event.modifierFlags.contains(.option), shift: event.modifierFlags.contains(.shift))
    switch result {
    case .ignored:
      switch key {
      case .tab: window?.selectNextKeyView(self)
      case .backtab: window?.selectPreviousKeyView(self)
      default: super.keyDown(with: event)
      }
    case .handled:
      if state.selection != before { onSelect(state.selection) }
    case .commit:
      if state.selection != before { onSelect(state.selection) }
      onLiveChange(state.rules)
      onCommit(state.rules)
    }
  }

  // MARK: exact input

  /// The open exact-input popover: its numbers, whether it has been settled (applied or cancelled), and the key monitor
  /// that notices Esc however the popover ends up closing.
  private struct PreciseSession {
    let model: RulePreciseModel
    var settled = false
    var monitor: Any?
  }

  private var precise: PreciseSession?

  func showPrecise(_ index: Int) {
    guard state.rules.indices.contains(index) else { return }
    popover?.close()
    let model = RulePreciseModel(editor: state.editor, index: index)
    let content = RulePreciseView(
      model: model,
      onApply: { [weak self] in self?.applyPrecise() ?? false },
      onCancel: { [weak self] in self?.cancelPrecise() })
    let controller = NSHostingController(rootView: content)
    controller.sizingOptions = [.preferredContentSize]
    let popover = NSPopover()
    popover.contentViewController = controller
    popover.behavior = .transient
    popover.delegate = self
    self.popover = popover
    var session = PreciseSession(model: model)
    session.monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
      if event.keyCode == 53 { MainActor.assumeIsolated { self?.precise?.settled = true } }
      return event
    }
    precise = session
    let block = geometry.block(index, in: state.rules)
    let anchor = CGRect(x: block.midX - 2, y: block.minY, width: 4, height: max(4, block.height))
    popover.show(relativeTo: anchor, of: self, preferredEdge: .maxY)
  }

  /// Return: apply if the numbers are fine, else stay open showing why.
  private func applyPrecise() -> Bool {
    guard var session = precise, !session.settled else { return false }
    let model = session.model
    guard state.apply(index: model.index, temperature: model.temperatureValue, percent: model.percentValue) else { return false }
    session.settled = true
    precise = session
    popover?.close()
    onLiveChange(state.rules)
    onCommit(state.rules)
    return true
  }

  /// Esc: leave everything as it was.
  private func cancelPrecise() {
    precise?.settled = true
    popover?.close()
  }

  /// A click outside closes the popover: valid numbers are kept, invalid ones dropped.
  func popoverDidClose(_ notification: Notification) {
    guard let session = precise else { return }
    precise = nil
    if let monitor = session.monitor { NSEvent.removeMonitor(monitor) }
    popover = nil
    guard !session.settled else { return }
    let model = session.model
    if state.apply(index: model.index, temperature: model.temperatureValue, percent: model.percentValue) {
      onLiveChange(state.rules)
      onCommit(state.rules)
    }
  }

  // MARK: accessibility

  /// Each step is one adjustable element (up and down change the speed), with the rest as custom actions.
  override func accessibilityChildren() -> [Any]? {
    let rules = state.rules
    let g = geometry
    return rules.indices.map { index in
      let element = RuleStepElement()
      element.setAccessibilityParent(self)
      element.setAccessibilityRole(.slider)
      element.setAccessibilityLabel(RuleChartText.segmentLabel(index: index, rule: rules[index]))
      element.setAccessibilityValue("\(rules[index].percent)%")
      element.setAccessibilitySelected(state.selection == index)
      element.setAccessibilityFrameInParentSpace(g.block(index, in: rules))
      element.onIncrement = { [weak self] in self?.adjust(index, percent: 5) }
      element.onDecrement = { [weak self] in self?.adjust(index, percent: -5) }
      element.onPress = { [weak self] in self?.select(index) }
      var actions: [(String, () -> Void)] = [
        ("提高转速", { [weak self] in self?.adjust(index, percent: 5) }),
        ("降低转速", { [weak self] in self?.adjust(index, percent: -5) }),
        ("提高起始温度", { [weak self] in self?.adjust(index, temperature: 1) }),
        ("降低起始温度", { [weak self] in self?.adjust(index, temperature: -1) }),
      ]
      if state.editor.canRemove {
        actions.append(("删除这一档", { [weak self] in self?.removeAccessible(index) }))
      }
      if canPreview {
        actions.append(("试听 \(Int(RulePreview.duration)) 秒", { [weak self] in
          self?.select(index)
          self?.onPreview(index)
        }))
      }
      element.setAccessibilityCustomActions(actions.map { name, run in
        NSAccessibilityCustomAction(name: name) { run(); return true }
      })
      return element
    }
  }

  private func adjust(_ index: Int, percent: Int = 0, temperature: Int = 0) {
    let before = state.selection
    let effect = state.adjust(index, percent: percent, temperature: temperature)
    finish(effect, selectionBefore: before, rulesBefore: state.rules)
    NSAccessibility.post(element: self, notification: .layoutChanged)
  }

  private func removeAccessible(_ index: Int) {
    let before = state.selection
    let effect = state.remove(index)
    finish(effect, selectionBefore: before, rulesBefore: state.rules)
  }
}

private final class RuleStepElement: NSAccessibilityElement {
  var onIncrement: () -> Void = {}
  var onDecrement: () -> Void = {}
  var onPress: () -> Void = {}

  override func accessibilityPerformIncrement() -> Bool {
    onIncrement()
    return true
  }

  override func accessibilityPerformDecrement() -> Bool {
    onDecrement()
    return true
  }

  override func accessibilityPerformPress() -> Bool {
    onPress()
    return true
  }
}

/// The chart inside the SwiftUI settings form.
struct RuleChart: NSViewRepresentable {
  @ObservedObject var model: SettingsModel

  func makeNSView(context: Context) -> RuleChartView {
    let view = RuleChartView(frame: .zero)
    view.onLiveChange = { [weak model] rules in model?.liveRulesChanged(rules) }
    view.onCommit = { [weak model] rules in model?.commitRules(rules) }
    view.onSelect = { [weak model] index in model?.selectStep(index) }
    view.onPreview = { [weak model] _ in model?.startPreview() }
    return view
  }

  func updateNSView(_ view: RuleChartView, context: Context) {
    view.nowTemperature = model.markerReading.temperature
    view.nowRulePercent = model.markerReading.rulePercent
    view.canPreview = model.canPreview
    if let fixed = model.chartFixture {
      // Screenshots: a given hover or drag state.
      view.state = fixed
      return
    }
    // Not while a line is being dragged: the view's own state is the truth until release.
    guard view.state.drag == nil else { return }
    var next = view.state
    next.setRules(model.rules)
    next.selection = model.selection
    view.state = next
  }
}
