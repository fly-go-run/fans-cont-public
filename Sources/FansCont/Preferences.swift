import Foundation

/// The app's own switches, kept in UserDefaults. The fan preferences (auto, bias, quieter on battery) live in
/// config.json instead, because the agent and `fan` read them too.
enum Preferences {
  /// A number next to the menu bar icon.
  static let showMenuBarTemperature = "showMenuBarTemperature"
  static let showMenuBarTemperatureDefault = false

  /// System notifications for thermal protection and fan faults.
  static let notifyOnProblems = "notifyOnProblems"
  static let notifyOnProblemsDefault = true

  static func registerDefaults() {
    UserDefaults.standard.register(defaults: [
      showMenuBarTemperature: showMenuBarTemperatureDefault, notifyOnProblems: notifyOnProblemsDefault,
    ])
  }

  static var notifiesOnProblems: Bool {
    UserDefaults.standard.object(forKey: notifyOnProblems) as? Bool ?? notifyOnProblemsDefault
  }

  static var showsMenuBarTemperature: Bool {
    UserDefaults.standard.object(forKey: showMenuBarTemperature) as? Bool ?? showMenuBarTemperatureDefault
  }
}
