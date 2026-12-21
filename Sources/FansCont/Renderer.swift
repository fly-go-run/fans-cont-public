import AppKit
import FanCore
import SwiftUI

/// `FansCont render <dir>`: writes @2x PNGs of the popup (fixed fixtures, light and dark), of the Settings window
/// and of the menu bar icons (alone and with the temperature), so the design can be reviewed without running the
/// app against real hardware.
///
/// The popup is drawn through NSHostingView so the real AppKit slider and switch appear. A real popup
/// sits on a translucent system material, which can't be captured offscreen; the renders use a flat
/// window-background colour on a neutral backdrop instead.
@MainActor
enum Renderer {
  struct Fixture {
    let file: String
    let input: StatusInput
  }

  struct Appearance {
    let suffix: String
    let name: NSAppearance.Name
    let backdrop: NSColor
  }

  static let appearances = [
    Appearance(suffix: "light", name: .aqua, backdrop: NSColor(white: 0.80, alpha: 1)),
    Appearance(suffix: "dark", name: .darkAqua, backdrop: NSColor(white: 0.09, alpha: 1)),
  ]

  static func run(outputDirectory: URL) -> Int32 {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    do {
      try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
      for appearance in appearances {
        var panels: [(String, CGImage)] = []
        for fixture in fixtures {
          let image = try renderPanel(MenuStatus.make(fixture.input), appearance: appearance)
          let name = "\(fixture.file)-\(appearance.suffix).png"
          try write(image, to: outputDirectory.appendingPathComponent(name))
          panels.append((fixture.file, image))
        }
        let sheet = contactSheet(panels, columns: 5, backdrop: appearance.backdrop, appearance: appearance)
        try write(sheet, to: outputDirectory.appendingPathComponent("panels-\(appearance.suffix).png"))

        var windows: [(String, CGImage)] = []
        for fixture in settingsFixtures {
          let image = try renderSettings(fixture.model, appearance: appearance)
          try write(image, to: outputDirectory.appendingPathComponent("\(fixture.file)-\(appearance.suffix).png"))
          windows.append((fixture.file, image))
        }
        let windowSheet = contactSheet(windows, columns: 3, backdrop: appearance.backdrop, appearance: appearance)
        try write(windowSheet, to: outputDirectory.appendingPathComponent("settings-\(appearance.suffix).png"))

        var popovers: [(String, CGImage)] = []
        for fixture in preciseFixtures {
          let content = RulePreciseView(
            model: RulePreciseModel(
              editor: fixture.editor, index: fixture.index, temperatureText: fixture.temperature, percentText: fixture.percent))
          let image = try snapshot(content, appearance: appearance, corner: 10)
          try write(image, to: outputDirectory.appendingPathComponent("\(fixture.file)-\(appearance.suffix).png"))
          popovers.append((fixture.file, image))
        }
        try write(
          contactSheet(popovers, columns: 2, backdrop: appearance.backdrop, appearance: appearance),
          to: outputDirectory.appendingPathComponent("rule-popovers-\(appearance.suffix).png"))
        try write(
          try renderMenuBarStrip(appearance: appearance),
          to: outputDirectory.appendingPathComponent("menubar-temperature-\(appearance.suffix).png"))
      }
      try write(iconSheet(scale: 1, labels: false), to: outputDirectory.appendingPathComponent("icons@1x.png"))
      try write(iconSheet(scale: 2, labels: false), to: outputDirectory.appendingPathComponent("icons@2x.png"))
      try write(iconSheet(scale: 6, labels: true), to: outputDirectory.appendingPathComponent("icons-labeled@6x.png"))
      print("Wrote screenshots to \(outputDirectory.path)")
      return 0
    } catch {
      CommandLineTool.fail("render failed: \(error.localizedDescription)")
      return 1
    }
  }

  // MARK: popup

  static let margin: CGFloat = 20
  static let scale: CGFloat = 2

  static func renderPanel(_ status: MenuStatus, appearance: Appearance) throws -> CGImage {
    try snapshot(PanelView(status: status), appearance: appearance, corner: 12)
  }

  /// The Settings window: a title bar strip (the real one is drawn by AppKit) over the form.
  static func renderSettings(_ model: SettingsModel, appearance: Appearance) throws -> CGImage {
    let content = VStack(spacing: 0) {
      Text("设置").font(.system(size: 13, weight: .semibold)).frame(maxWidth: .infinity).frame(height: 28)
      SettingsView(model: model)
    }
    return try snapshot(content, appearance: appearance, corner: 10)
  }

  /// Status item strips: each icon with a temperature next to it, then the icon alone, on a menu bar background.
  static func renderMenuBarStrip(appearance: Appearance) throws -> CGImage {
    let bar = appearance.suffix == "dark" ? Color(white: 0.16) : Color(white: 0.91)
    let items: [(MenuIcon, Double?)] = [(.system, 61.4), (.auto, 94.2), (.manual, 71.0), (.off, 64.0), (.attention, 108.4)]
    func status(_ icon: MenuIcon, _ temperature: Double?) -> MenuStatus {
      MenuStatus(icon: icon, headline: "", detail: nil, menuBarTemperature: temperature)
    }
    let strip = HStack(spacing: 18) {
      ForEach(Array(items.enumerated()), id: \.offset) { _, item in
        MenuBarLabel(status: status(item.0, item.1), showsTemperature: true)
      }
      Divider().frame(height: 14)
      ForEach(Array(items.enumerated()), id: \.offset) { _, item in
        MenuBarLabel(status: status(item.0, item.1), showsTemperature: false)
      }
    }
    .foregroundStyle(.primary)
    .padding(.horizontal, 14)
    .frame(height: 24)
    .background(bar)
    return try snapshot(strip, appearance: appearance, corner: 0, margin: 0, chrome: false)
  }

  /// Draws a view on a window-coloured rounded card over the review backdrop, with the real AppKit/SwiftUI controls
  /// swapped for look-alikes (see `drawnControls`).
  private static func snapshot(
    _ content: some View, appearance: Appearance, corner: CGFloat, margin: CGFloat = margin, chrome: Bool = true
  ) throws -> CGImage {
    let card: AnyView
    if chrome {
      card = AnyView(
        content
          .environment(\.drawnControls, true)
          .background(Color(nsColor: .windowBackgroundColor))
          .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
          .overlay(RoundedRectangle(cornerRadius: corner, style: .continuous).strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5))
          .shadow(color: .black.opacity(0.25), radius: 8, y: 3))
    } else {
      card = AnyView(content.environment(\.drawnControls, true))
    }
    let panel =
      card
      .padding(margin)
      .background(Color(nsColor: appearance.backdrop))
    let host = NSHostingView(rootView: panel)
    host.appearance = NSAppearance(named: appearance.name)
    let size = host.fittingSize
    host.frame = NSRect(origin: .zero, size: size)

    let window = KeyableWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
    window.appearance = NSAppearance(named: appearance.name)
    window.contentView = host
    window.isReleasedWhenClosed = false
    window.makeKeyAndOrderFront(nil)
    host.layoutSubtreeIfNeeded()
    // Let SwiftUI and AppKit settle (the slider and switch lay out lazily).
    for _ in 0..<3 {
      RunLoop.current.run(until: Date().addingTimeInterval(0.05))
    }

    guard
      let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: Int(size.width * scale), pixelsHigh: Int(size.height * scale),
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
    else { throw RenderError.bitmap }
    rep.size = size
    host.cacheDisplay(in: host.bounds, to: rep)
    window.orderOut(nil)
    guard let image = rep.cgImage else { throw RenderError.bitmap }
    return image
  }

  private final class KeyableWindow: NSWindow {
    override var canBecomeKey: Bool { true }
  }

  // MARK: icons

  /// Menu bar strips (light and dark) with every icon, at 1x / 2x pixels. Strip height is the real 22 pt menu bar.
  static func iconSheet(scale: CGFloat, labels: Bool) -> CGImage {
    let icons = MenuIcon.allCases
    let cell: CGFloat = labels ? 56 : 36
    let barHeight: CGFloat = 22
    let captionHeight: CGFloat = labels ? 16 : 0
    let rowGap: CGFloat = labels ? 8 : 0
    let width = cell * CGFloat(icons.count)
    let height = (barHeight + captionHeight + rowGap) * 2

    let context = bitmapContext(width: width, height: height, scale: scale)
    context.setFillColor(CGColor(gray: 0.97, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let bars: [(bg: CGColor, fg: CGColor, caption: NSColor)] = [
      (CGColor(gray: 0.91, alpha: 1), CGColor(gray: 0, alpha: 0.88), .black),
      (CGColor(gray: 0.16, alpha: 1), CGColor(gray: 1, alpha: 0.88), .white),
    ]
    for (row, bar) in bars.enumerated() {
      // CoreGraphics origin is bottom-left: row 0 (light) goes on top.
      let top = height - CGFloat(row) * (barHeight + captionHeight + rowGap)
      let barBottom = top - barHeight
      context.setFillColor(bar.bg)
      context.fill(CGRect(x: 0, y: barBottom, width: width, height: barHeight))
      for (index, icon) in icons.enumerated() {
        let originX = CGFloat(index) * cell + (cell - FanIcon.size.width) / 2
        let originY = barBottom + (barHeight - FanIcon.size.height) / 2
        // Draw the glyph on its own transparent layer so knocked-out gaps stay gaps.
        let layer = bitmapContext(width: FanIcon.size.width, height: FanIcon.size.height, scale: scale)
        FanIcon.draw(icon, in: layer, color: bar.fg)
        if let image = layer.makeImage() {
          context.draw(image, in: CGRect(x: originX, y: originY, width: FanIcon.size.width, height: FanIcon.size.height))
        }
        if labels {
          drawText(icon.rawValue, in: context, at: CGPoint(x: CGFloat(index) * cell + cell / 2, y: barBottom - 13), color: NSColor(white: 0.4, alpha: 1))
        }
      }
    }
    return context.makeImage()!
  }

  // MARK: contact sheet

  static func contactSheet(_ panels: [(String, CGImage)], columns: Int, backdrop: NSColor, appearance: Appearance) -> CGImage {
    let cellWidth = panels.map { CGFloat($0.1.width) / scale }.max() ?? 0
    let cellHeight = (panels.map { CGFloat($0.1.height) / scale }.max() ?? 0) + 18
    let rows = (panels.count + columns - 1) / columns
    let context = bitmapContext(width: cellWidth * CGFloat(columns), height: cellHeight * CGFloat(rows), scale: scale)
    context.setFillColor(backdrop.cgColor)
    context.fill(CGRect(x: 0, y: 0, width: cellWidth * CGFloat(columns), height: cellHeight * CGFloat(rows)))
    let captionColor: NSColor = appearance.suffix == "dark" ? NSColor(white: 0.7, alpha: 1) : NSColor(white: 0.25, alpha: 1)
    for (index, panel) in panels.enumerated() {
      let column = CGFloat(index % columns)
      let row = CGFloat(index / columns)
      let width = CGFloat(panel.1.width) / scale
      let height = CGFloat(panel.1.height) / scale
      let x = column * cellWidth
      let top = cellHeight * (CGFloat(rows) - row)
      context.draw(panel.1, in: CGRect(x: x, y: top - 18 - height, width: width, height: height))
      drawText(panel.0, in: context, at: CGPoint(x: x + cellWidth / 2, y: top - 12), color: captionColor)
    }
    return context.makeImage()!
  }

  // MARK: helpers

  static func bitmapContext(width: CGFloat, height: CGFloat, scale: CGFloat) -> CGContext {
    let context = CGContext(
      data: nil, width: Int(width * scale), height: Int(height * scale), bitsPerComponent: 8, bytesPerRow: 0,
      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.scaleBy(x: scale, y: scale)
    return context
  }

  static func drawText(_ text: String, in context: CGContext, at point: CGPoint, color: NSColor) {
    let attributes: [NSAttributedString.Key: Any] = [
      .font: NSFont.monospacedSystemFont(ofSize: 9, weight: .regular), .foregroundColor: color,
    ]
    let string = NSAttributedString(string: text, attributes: attributes)
    let size = string.size()
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
    string.draw(at: CGPoint(x: point.x - size.width / 2, y: point.y - size.height / 2))
    NSGraphicsContext.restoreGraphicsState()
  }

  static func write(_ image: CGImage, to url: URL) throws {
    let rep = NSBitmapImageRep(cgImage: image)
    guard let data = rep.representation(using: .png, properties: [:]) else { throw RenderError.bitmap }
    try data.write(to: url)
  }

  enum RenderError: LocalizedError {
    case bitmap
    var errorDescription: String? { "could not create bitmap" }
  }
}
