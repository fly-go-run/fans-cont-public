import AppKit
import Combine
import SwiftUI

/// The one Settings window. Opening it again brings the existing window forward.
///
/// FansCont is an accessory app (no Dock icon, no menu bar of its own), so the window has to activate the app
/// itself, and ⌘W, which normally comes from the menu bar, is handled by the window.
@MainActor
final class SettingsWindowController: NSObject {
  static let shared = SettingsWindowController()

  private let model = SettingsModel()
  private var window: NSWindow?
  private var hosting: NSHostingController<SettingsRoot>?
  private var closeObserver: NSObjectProtocol?
  private var sizeObserver: AnyCancellable?

  func show() {
    model.refresh()
    let isNew = self.window == nil
    let window = self.window ?? makeWindow()
    self.window = window
    fitToContent(animated: false)
    if isNew { window.center() }
    // While the window is up, the chart's "now" marker follows live readings.
    AppModel.shared.setSettingsVisible(true)
    if window.isMiniaturized { window.deminiaturize(nil) }
    NSApp.activate(ignoringOtherApps: true)
    window.makeKeyAndOrderFront(nil)
  }

  private func makeWindow() -> NSWindow {
    let view = SettingsRoot(content: SettingsView(model: model, window: { [weak self] in self?.window }))
    let hosting = NSHostingController(rootView: view)
    // The window follows the form's height as rows appear (the rules chart, login approval, denied
    // notifications), but not through `sizingOptions`: letting AppKit resize the window from SwiftUI's preferred
    // size inside a layout pass can loop (a grouped Form re-requests constraints as the frame changes) until
    // AppKit throws. Instead the height is measured after each model change and applied outside layout.
    hosting.sizingOptions = []
    self.hosting = hosting
    let window = SettingsPanelWindow(contentViewController: hosting)
    window.title = "设置"
    window.styleMask = [.titled, .closable]
    window.isReleasedWhenClosed = false
    sizeObserver = model.objectWillChange.sink { [weak self] _ in
      // objectWillChange fires before the change: measure on the next turn of the run loop.
      DispatchQueue.main.async { self?.fitToContent(animated: true) }
    }
    closeObserver = NotificationCenter.default.addObserver(
      forName: NSWindow.willCloseNotification, object: window, queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated {
        self?.model.windowClosed()
        AppModel.shared.setSettingsVisible(false)
      }
    }
    return window
  }
}

extension SettingsWindowController {
  /// Sizes the window to the form's ideal height, keeping its top edge where it is.
  fileprivate func fitToContent(animated: Bool) {
    guard let window, let hosting else { return }
    let ideal = hosting.sizeThatFits(in: NSSize(width: SettingsView.width, height: 10_000))
    guard ideal.height > 0 else { return }
    let content = NSSize(width: SettingsView.width, height: ceil(ideal.height))
    var frame = window.frameRect(forContentRect: NSRect(origin: .zero, size: content))
    guard abs(frame.height - window.frame.height) > 0.5 || abs(frame.width - window.frame.width) > 0.5 else { return }
    frame.origin = NSPoint(x: window.frame.minX, y: window.frame.maxY - frame.height)
    window.setFrame(frame, display: true, animate: animated && window.isVisible)
  }
}

/// The form at its natural height. A grouped Form otherwise takes whatever height it is offered, so measuring it
/// would just return the proposal.
struct SettingsRoot: View {
  let content: SettingsView

  var body: some View {
    content.fixedSize(horizontal: false, vertical: true)
  }
}

private final class SettingsPanelWindow: NSWindow {
  override func performKeyEquivalent(with event: NSEvent) -> Bool {
    if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command, event.charactersIgnoringModifiers == "w" {
      close()
      return true
    }
    return super.performKeyEquivalent(with: event)
  }
}
