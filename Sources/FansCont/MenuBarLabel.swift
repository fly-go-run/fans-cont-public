import FanCore
import SwiftUI

/// What the status item shows: the icon, and optionally the temperature to its right ("61°", monospaced digits so the
/// item doesn't jitter in width). The text takes the menu bar's own font and colour.
struct MenuBarLabel: View {
  let status: MenuStatus
  let showsTemperature: Bool

  private var temperatureText: String? {
    showsTemperature ? status.menuBarTemperatureText : nil
  }

  var body: some View {
    HStack(spacing: 3) {
      Image(nsImage: FanIcon.image(for: status.icon))
      if let temperatureText {
        Text(temperatureText).monospacedDigit()
      }
    }
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(status.iconLabel + (temperatureText.map { "，\($0.dropLast()) 度" } ?? ""))
  }
}

/// The real status item's label: follows the setting.
struct LiveMenuBarLabel: View {
  let status: MenuStatus
  @AppStorage(Preferences.showMenuBarTemperature) private var showsTemperature = Preferences.showMenuBarTemperatureDefault

  var body: some View {
    MenuBarLabel(status: status, showsTemperature: showsTemperature)
  }
}
