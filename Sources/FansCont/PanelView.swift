import FanCore
import SwiftUI

/// The popup. A title group (who is in charge, numbers, and at most one line about something wrong), then the on/off
/// switch with the one preference under it (so the switch never moves when the preference comes and goes); below
/// the divider the menu rows: the one thing that can be done now, then settings, quit.
struct PanelView: View {
  static let width: CGFloat = 280

  let status: MenuStatus
  var onBias: @MainActor @Sendable (Double) -> Void = { _ in }
  var onAuto: @MainActor @Sendable (Bool) -> Void = { _ in }
  var onAction: @MainActor @Sendable (PrimaryAction) -> Void = { _ in }
  var onSettings: @MainActor @Sendable () -> Void = {}
  var onQuit: @MainActor @Sendable () -> Void = {}

  @Environment(\.drawnControls) private var drawnControls

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      VStack(alignment: .leading, spacing: 0) {
        titleGroup
        if status.showsAutoSwitch {
          autoSwitch.padding(.top, 16)
        }
        if status.showsBias {
          biasSlider.padding(.top, 10)
        }
      }
      .padding(.horizontal, 14)
      .padding(.top, 13)
      .padding(.bottom, 12)

      Divider()

      VStack(spacing: 0) {
        if let action = status.primaryAction {
          menuRow(action.title) { onAction(action) }
        }
        menuRow("设置…", shortcut: ",", action: onSettings)
        menuRow("退出 FansCont", shortcut: "q", action: onQuit)
      }
      .padding(5)
    }
    .frame(width: Self.width)
  }

  private func menuRow(
    _ title: String, shortcut: KeyEquivalent? = nil, action: @escaping @MainActor @Sendable () -> Void
  ) -> some View {
    Button(action: action) {
      HStack {
        Text(title)
        Spacer()
      }
    }
    .buttonStyle(MenuRowStyle())
    .optionalKeyboardShortcut(shortcut)
  }

  /// Headline, numbers, and the notice as the last line.
  private var titleGroup: some View {
    VStack(alignment: .leading, spacing: 6) {
      VStack(alignment: .leading, spacing: 3) {
        Text(status.headline)
          .font(.system(size: 13, weight: .medium))
          .fixedSize(horizontal: false, vertical: true)
        if let detail = status.detail {
          Text(detail)
            .font(.system(size: 11))
            .monospacedDigit()
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
      }
      .accessibilityElement(children: .ignore)
      .accessibilityLabel(status.accessibleSummary)

      if let notice = status.notice {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
          Image(systemName: "exclamationmark.triangle.fill")
            .font(.system(size: 11))
            .foregroundStyle(Color.orange)
            .accessibilityHidden(true)
          Text(notice.text)
            .font(.system(size: 12))
            .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
      }
    }
  }

  private var biasSlider: some View {
    HStack(spacing: 8) {
      Text("安静").font(.system(size: 11)).foregroundStyle(.secondary).accessibilityHidden(true)
      slider
        .help(status.biasHelp)
        .accessibilityLabel("风扇偏好，安静到凉快")
        .accessibilityValue(BiasScale.label(status.bias))
      Text("凉快").font(.system(size: 11)).foregroundStyle(.secondary).accessibilityHidden(true)
    }
  }

  @ViewBuilder private var slider: some View {
    let binding = Binding(get: { status.bias }, set: { onBias($0) })
    if drawnControls {
      DrawnSlider(value: status.bias, range: BiasScale.range, step: BiasScale.step)
    } else {
      Slider(value: binding, in: BiasScale.range, step: BiasScale.step)
    }
  }

  @ViewBuilder private var autoToggle: some View {
    if drawnControls {
      DrawnSwitch(isOn: status.auto)
    } else {
      Toggle("高温时自动提速", isOn: Binding(get: { status.auto }, set: { onAuto($0) }))
        .labelsHidden()
        .toggleStyle(.switch)
        .controlSize(.small)
    }
  }

  /// One element for VoiceOver (a labelled switch); clicking the words flips it too.
  private var autoSwitch: some View {
    HStack {
      Text("高温时自动提速").font(.system(size: 13))
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .onTapGesture { onAuto(!status.auto) }
      autoToggle
    }
    .accessibilityRepresentation {
      Toggle("高温时自动提速", isOn: Binding(get: { status.auto }, set: { onAuto($0) }))
    }
  }
}

extension View {
  @ViewBuilder fileprivate func optionalKeyboardShortcut(_ key: KeyEquivalent?) -> some View {
    if let key { keyboardShortcut(key, modifiers: .command) } else { self }
  }
}

/// A full-width text row with a hover highlight, like a menu item.
private struct MenuRowStyle: ButtonStyle {
  func makeBody(configuration: Configuration) -> some View {
    Row(configuration: configuration)
  }

  private struct Row: View {
    let configuration: ButtonStyle.Configuration
    @State private var hovering = false

    var body: some View {
      configuration.label
        .font(.system(size: 13))
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
          RoundedRectangle(cornerRadius: 5, style: .continuous)
            .fill(Color.primary.opacity(configuration.isPressed ? 0.14 : hovering ? 0.08 : 0))
        )
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
    }
  }
}

// MARK: screenshot-only controls

extension EnvironmentValues {
  /// Draw the slider and switch in SwiftUI instead of using AppKit's. The `render` command needs it:
  /// offscreen, AppKit draws its controls in the gray style of an inactive window.
  @Entry var drawnControls = false
}

/// Look-alikes of the system slider and switch, in the active (accent colour) style. Never used in the real popup.
private struct DrawnSlider: View {
  let value: Double
  let range: ClosedRange<Double>
  let step: Double

  var body: some View {
    GeometryReader { proxy in
      let knob: CGFloat = 20
      let travel = proxy.size.width - knob
      let fraction = (value - range.lowerBound) / (range.upperBound - range.lowerBound)
      let stops = Int(((range.upperBound - range.lowerBound) / step).rounded()) + 1
      ZStack(alignment: .leading) {
        Capsule().fill(Color.primary.opacity(0.14)).frame(height: 7)
        Capsule().fill(Color.accentColor).frame(width: knob / 2 + travel * fraction, height: 7)
        ForEach(0..<stops, id: \.self) { stop in
          Circle().fill(Color.primary.opacity(0.35)).frame(width: 1.5, height: 1.5)
            .offset(x: knob / 2 + travel * CGFloat(stop) / CGFloat(stops - 1) - 0.75, y: 10)
        }
        Circle().fill(Color.white).frame(width: knob, height: knob)
          .shadow(color: .black.opacity(0.3), radius: 1.5, y: 0.5)
          .overlay(Circle().strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.5))
          .offset(x: travel * fraction)
      }
      .frame(maxHeight: .infinity)
    }
    .frame(height: 22)
  }
}

struct DrawnSwitch: View {
  let isOn: Bool

  var body: some View {
    ZStack(alignment: isOn ? .trailing : .leading) {
      Capsule().fill(isOn ? Color.accentColor : Color.primary.opacity(0.18))
      Circle().fill(Color.white).padding(2)
        .shadow(color: .black.opacity(0.25), radius: 1, y: 0.5)
    }
    .frame(width: 44, height: 24)
  }
}

/// Look-alike of the system segmented control, in the active style, for the screenshots.
struct DrawnSegmented: View {
  let titles: [String]
  let selected: Int

  var body: some View {
    HStack(spacing: 0) {
      ForEach(Array(titles.enumerated()), id: \.offset) { index, title in
        Text(title)
          .font(.system(size: 13))
          .frame(maxWidth: .infinity)
          .frame(height: 22)
          .background(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
              .fill(index == selected ? Color.accentColor : Color.clear))
          .foregroundStyle(index == selected ? Color.white : Color.primary)
      }
    }
    .padding(2)
    .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.primary.opacity(0.1)))
  }
}
