import FanCore
import Foundation
import UserNotifications

/// System notifications for the few things worth interrupting for. Does nothing outside an app bundle
/// (`swift run`, tests), where UserNotifications can't work.
///
/// A click on a notification does nothing: a menu bar popup can't be opened from outside, and the notification
/// already says what happened.
@MainActor
final class Notifier: NSObject, UNUserNotificationCenterDelegate {
  static let shared = Notifier()

  static var isAvailable: Bool { Bundle.main.bundleURL.pathExtension == "app" }

  private var center: UNUserNotificationCenter { .current() }

  func start() {
    guard Self.isAvailable else { return }
    center.delegate = self
  }

  /// Asks once, the first time it is needed. Does nothing if the user has already answered.
  func requestAuthorizationIfNeeded() async {
    guard Self.isAvailable else { return }
    let settings = await center.notificationSettings()
    guard settings.authorizationStatus == .notDetermined else { return }
    _ = try? await center.requestAuthorization(options: [.alert])
  }

  /// The user turned notifications off for FansCont in System Settings.
  func isDenied() async -> Bool {
    guard Self.isAvailable else { return false }
    return await center.notificationSettings().authorizationStatus == .denied
  }

  func post(_ alert: AlertTracker.Alert, now: Date = Date()) {
    guard Self.isAvailable else { return }
    let content = UNMutableNotificationContent()
    content.title = alert.title
    content.body = alert.body(now: now)
    center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
  }

  /// The app is "active" while its popup is up, and banners should still show.
  nonisolated func userNotificationCenter(
    _ center: UNUserNotificationCenter, willPresent notification: UNNotification
  ) async -> UNNotificationPresentationOptions {
    [.banner]
  }
}
