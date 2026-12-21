import AppKit
import FanCore

/// The menu bar glyph: a three-blade fan, drawn in code so it stays sharp at any scale.
///
///   system     outlined blades        macOS is in charge (the lightest look)
///   auto       solid blades           FansCont is driving
///   manual     solid blades in a ring a manual setting holds the fans
///   off        outlined, dimmed       automatic control is off
///   attention  outlined, with a dot   something needs a look
///
/// Everything is one colour with alpha, so it works as a template image (the system tints it for
/// light, dark and highlighted menu bars).
enum FanIcon {
  /// Canvas in points. Status item images this size sit comfortably in a 22 pt menu bar.
  static let size = CGSize(width: 18, height: 18)
  private static let lineWidth: CGFloat = 1.3

  /// Template image for the status item.
  @MainActor static func image(for icon: MenuIcon) -> NSImage {
    if let cached = cache[icon] { return cached }
    // Explicitly @Sendable: AppKit may call this on a background thread, and a closure created in a
    // main-actor method would otherwise be main-actor isolated and trap there.
    let image = NSImage(size: size, flipped: false) { @Sendable _ in
      guard let context = NSGraphicsContext.current?.cgContext else { return false }
      draw(icon, in: context, color: CGColor(gray: 0, alpha: 1))
      return true
    }
    image.isTemplate = true
    cache[icon] = image
    return image
  }

  @MainActor private static var cache: [MenuIcon: NSImage] = [:]

  /// Draws into `context` with the origin at the bottom-left of the 18 × 18 pt canvas.
  static func draw(_ icon: MenuIcon, in context: CGContext, color: CGColor) {
    context.saveGState()
    defer { context.restoreGState() }
    context.setFillColor(color)
    context.setStrokeColor(color)
    context.setLineWidth(lineWidth)
    context.setLineJoin(.round)
    context.setLineCap(.round)
    if icon == .off { context.setAlpha(0.4) }

    let solid = icon == .auto || icon == .manual
    // Sizes are tuned so the five icons weigh about the same: the ring and the badge take room,
    // so the fan shrinks there.
    let fanScale: CGFloat
    let fanCenter: CGPoint
    switch icon {
    case .manual:
      fanScale = 0.8
      fanCenter = CGPoint(x: 9, y: 9)
    case .attention:
      fanScale = 0.86
      fanCenter = CGPoint(x: 8.4, y: 9.6)
    default:
      fanScale = 1
      fanCenter = CGPoint(x: 9, y: 9)
    }

    context.saveGState()
    context.translateBy(x: fanCenter.x, y: fanCenter.y)
    context.scaleBy(x: fanScale, y: fanScale)
    // Keep the outline the same visual weight whatever the scale.
    context.setLineWidth(lineWidth / fanScale)
    for blade in 0..<3 {
      context.saveGState()
      context.rotate(by: -CGFloat(blade) * 2 * .pi / 3)
      context.addPath(bladePath())
      solid ? context.fillPath() : context.strokePath()
      context.restoreGState()
    }
    context.fillEllipse(in: CGRect(x: -0.95, y: -0.95, width: 1.9, height: 1.9))
    context.restoreGState()

    switch icon {
    case .manual:
      context.setLineWidth(lineWidth)
      context.strokeEllipse(in: CGRect(x: 9 - 7.5, y: 9 - 7.5, width: 15, height: 15))
    case .attention:
      let center = CGPoint(x: 14.6, y: 14.2)
      knockOut(context) { context.fillEllipse(in: CGRect(x: center.x - 3.4, y: center.y - 3.4, width: 6.8, height: 6.8)) }
      context.fillEllipse(in: CGRect(x: center.x - 2.5, y: center.y - 2.5, width: 5, height: 5))
    default:
      break
    }
  }

  /// Erases what `body` draws, leaving a gap around a badge or slash.
  private static func knockOut(_ context: CGContext, _ body: () -> Void) {
    context.saveGState()
    context.setBlendMode(.clear)
    body()
    context.restoreGState()
  }

  /// One blade pointing up from the hub at the origin. Swept to one side so three of them read as turning.
  private static func bladePath() -> CGPath {
    let path = CGMutablePath()
    path.move(to: CGPoint(x: -0.7, y: 2.2))
    path.addCurve(to: CGPoint(x: -2.1, y: 6.0), control1: CGPoint(x: -1.5, y: 3.2), control2: CGPoint(x: -2.3, y: 4.6))
    path.addCurve(to: CGPoint(x: 1.5, y: 6.3), control1: CGPoint(x: -1.8, y: 7.3), control2: CGPoint(x: 0.9, y: 7.3))
    path.addCurve(to: CGPoint(x: 0.8, y: 2.1), control1: CGPoint(x: 2.4, y: 4.6), control2: CGPoint(x: 2.0, y: 2.9))
    path.addCurve(to: CGPoint(x: -0.7, y: 2.2), control1: CGPoint(x: 0.4, y: 1.8), control2: CGPoint(x: -0.4, y: 1.8))
    path.closeSubpath()
    return path
  }
}
