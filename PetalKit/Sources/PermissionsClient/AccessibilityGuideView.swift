import SwiftUI

/// The step list that stays next to System Settings during the grant.
struct AccessibilityGuideView: View {
    let model: AccessibilityGuideModel
    let onBack: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            header
                .padding(.horizontal, 12)
                .padding(.vertical, 14)

            Divider()

            stepList
                .padding(6)
        }
        .animation(.snappy(duration: 0.25), value: model.activeStep)
        .animation(.snappy(duration: 0.25), value: model.choosesFromFilePanel)
    }

    private var header: some View {
        HStack(spacing: 10) {
            Button(action: onBack) {
                Image(systemName: "chevron.left")
                    .font(.footnote.weight(.semibold))
                    .frame(width: 26, height: 26)
                    .background(.quaternary, in: .circle)
                    .contentShape(.circle)
            }
            .buttonStyle(.plain)
            .help("Back to Petal")
            .accessibilityLabel("Back to Petal")

            Text("Accessibility")
                .font(.headline)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var stepList: some View {
        VStack(spacing: 2) {
            ForEach(Array(model.steps.enumerated()), id: \.element) { index, step in
                AccessibilityGuideStepRow(
                    number: index + 1,
                    step: step,
                    isActive: step == model.activeStep,
                    choosesFromFilePanel: model.choosesFromFilePanel
                )
            }
        }
    }
}

#if DEBUG
#Preview("macOS 27.3") {
    AccessibilityGuideView(model: AccessibilityGuideModel(flow: .protectionOverride)) {}
        .frame(width: 260)
}

#Preview("Switch list") {
    AccessibilityGuideView(model: AccessibilityGuideModel(flow: .switchList)) {}
        .frame(width: 260)
}
#endif
