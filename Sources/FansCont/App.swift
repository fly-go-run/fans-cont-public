import AppKit
import FanCore
import ServiceManagement
import SwiftUI

struct FansContApp: App {
  @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
  @StateObject private var model = AppModel.shared

  var body: some Scene {
    MenuBarExtra {
      PanelView(
        status: model.status,
        onBias: { model.setBias($0) },
        onAuto: { model.setAuto($0) },
        onAction: { action in
          switch action {
          case .fullSpeed: model.startFullSpeed()
          case .endFullSpeed, .endManual: model.endManual()
          case .openLoginItemsSettings: SMAppService.openSystemSettingsLoginItems()
          case .restartServices: model.restartServices()
          }
        },
        onSettings: { SettingsWindowController.shared.show() },
        onQuit: { NSApplication.shared.terminate(nil) }
      )
      .background(PopupVisibility { model.setOpen($0) })
    } label: {
      LiveMenuBarLabel(status: model.status)
    }
    .menuBarExtraStyle(.window)
  }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
  func applicationDidFinishLaunching(_ notification: Notification) {
    // Same as LSUIElement in the bundle; also keeps the Dock icon away when run from the build folder.
    NSApplication.shared.setActivationPolicy(.accessory)

    // A second copy (login item plus a manual launch) would add a second icon.
    if let id = Bundle.main.bundleIdentifier,
      NSRunningApplication.runningApplications(withBundleIdentifier: id).contains(where: { $0 != .current })
    {
      NSApplication.shared.terminate(nil)
      return
    }

    Preferences.registerDefaults()
    AppModel.shared.registerServicesAtLaunch()
    AppModel.shared.start()

    // Asked once, now, so the permission prompt doesn't first appear at the moment something overheats.
    Notifier.shared.start()
    if Preferences.notifiesOnProblems {
      Task { await Notifier.shared.requestAuthorizationIfNeeded() }
    }
  }
}

/// Tells the model when the popup is on screen. MenuBarExtra has no "is presented" binding, so watch its window.
struct PopupVisibility: NSViewRepresentable {
  let onChange: (Bool) -> Void

  func makeNSView(context: Context) -> Tracker {
    Tracker(onChange: onChange)
  }

  func updateNSView(_ view: Tracker, context: Context) {
    view.onChange = onChange
  }

  final class Tracker: NSView {
    var onChange: (Bool) -> Void
    private let tokens = TokenBag()
    private var last: Bool?

    init(onChange: @escaping (Bool) -> Void) {
      self.onChange = onChange
      super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      tokens.removeAll()
      guard let window else {
        report(false)
        return
      }
      let names: [Notification.Name] = [
        NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification,
        NSWindow.didChangeOcclusionStateNotification, NSWindow.willCloseNotification,
      ]
      for name in names {
        tokens.add(
          NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
            // The window finishes ordering in or out right after the notification.
            Task { @MainActor in self?.evaluate() }
          })
      }
      evaluate()
    }

    private func evaluate() {
      guard let window else { return report(false) }
      report(window.isVisible && window.occlusionState.contains(.visible))
    }

    private func report(_ visible: Bool) {
      guard visible != last else { return }
      last = visible
      onChange(visible)
    }
  }
}

/// Removes its notification observers when released.
private final class TokenBag: @unchecked Sendable {
  private var tokens: [NSObjectProtocol] = []

  func add(_ token: NSObjectProtocol) {
    tokens.append(token)
  }

  func removeAll() {
    tokens.forEach(NotificationCenter.default.removeObserver)
    tokens = []
  }

  deinit {
    removeAll()
  }
}
