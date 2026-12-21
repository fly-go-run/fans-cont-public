import FanCore
import SwiftUI

/// What the exact-input popover holds while it is open; the chart reads it back when the popover is closed by a click
/// outside (valid numbers are then applied, only Esc throws them away).
@MainActor
final class RulePreciseModel: ObservableObject {
  let editor: RuleEditor
  let index: Int
  @Published var temperature: String
  @Published var percent: String

  init(editor: RuleEditor, index: Int, temperatureText: String? = nil, percentText: String? = nil) {
    self.editor = editor
    self.index = index
    temperature = temperatureText ?? String(editor.rules[index].above)
    percent = percentText ?? String(editor.rules[index].percent)
  }

  var temperatureValue: Int? { Int(temperature.trimmingCharacters(in: .whitespaces)) }
  var percentValue: Int? { Int(percent.trimmingCharacters(in: .whitespaces)) }

  var problems: (temperature: RuleEditor.InputProblem?, percent: RuleEditor.InputProblem?) {
    editor.check(index: index, temperature: temperatureValue, percent: percentValue)
  }
}

/// The popover that opens on a double-click on a step: its two numbers typed exactly, "起始温度 [90] °C" and
/// "转速 [60] %". Return applies, Esc cancels; a number that breaks a limit gets what may be typed right under its field
/// and nothing is applied.
struct RulePreciseView: View {
  @ObservedObject var model: RulePreciseModel
  /// Returns false if the numbers were refused (the popover stays).
  var onApply: () -> Bool = { true }
  var onCancel: () -> Void = {}

  @FocusState private var focus: Field?

  private enum Field { case temperature, percent }

  var body: some View {
    let found = model.problems
    VStack(alignment: .leading, spacing: 10) {
      field("起始温度", unit: "°C", text: $model.temperature, field: .temperature, problem: found.temperature)
      field("转速", unit: "%", text: $model.percent, field: .percent, problem: found.percent)
    }
    .padding(14)
    .frame(width: 240)
    .onSubmit { _ = onApply() }
    .onExitCommand(perform: onCancel)
    .onAppear { focus = .temperature }
    .accessibilityElement(children: .contain)
    .accessibilityLabel("第 \(model.index + 1) 档")
  }

  private func field(_ title: String, unit: String, text: Binding<String>, field: Field, problem: RuleEditor.InputProblem?) -> some View {
    VStack(alignment: .leading, spacing: 4) {
      HStack(spacing: 6) {
        Text(title)
        Spacer()
        TextField(title, text: text)
          .labelsHidden()
          .multilineTextAlignment(.trailing)
          .monospacedDigit()
          .textFieldStyle(.roundedBorder)
          .frame(width: 60)
          .focused($focus, equals: field)
          .accessibilityLabel("\(title)，\(unit)")
        Text(unit)
          .foregroundStyle(.secondary)
          .frame(width: 22, alignment: .leading)
          .accessibilityHidden(true)
      }
      if let problem {
        Text(problem.message)
          .font(.caption)
          .foregroundStyle(Color(nsColor: .systemRed))
          .fixedSize(horizontal: false, vertical: true)
      }
    }
  }
}
