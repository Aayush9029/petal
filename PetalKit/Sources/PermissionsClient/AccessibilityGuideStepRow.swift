import SwiftUI

struct AccessibilityGuideStepRow: View {
    let number: Int
    let step: AccessibilityGuideStep
    let isActive: Bool
    let choosesFromFilePanel: Bool

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(number, format: .number)
                .font(.caption.weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(isActive ? AnyShapeStyle(.background) : AnyShapeStyle(.secondary))
                .frame(width: 22, height: 22)
                .background(isActive ? AnyShapeStyle(.primary) : AnyShapeStyle(.quaternary), in: .circle)

            Text(text)
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(.primary.opacity(isActive ? 0.1 : 0), in: .rect(cornerRadius: 12))
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isActive ? .isSelected : [])
    }

    /// The bold words are the names of the controls in System Settings.
    private var text: AttributedString {
        let markdown = switch step {
        case .clickAdd: "Click **+** below the app list"
        case .chooseApp where choosesFromFilePanel: "Select **Petal** in Applications, then click **Add**"
        case .chooseApp: "Choose **Petal** under Recently Requested"
        case .overrideProtections: "Click **Override System Protections**"
        case .acknowledgeWarnings: "Click **OK** for each warning, then click **Allow System & App Protection Override**"
        case .authenticate: "Enter your password and click **Modify Settings**"
        case .turnOnSwitch: "Turn on **Petal** in the list"
        case .confirmIdentity: "Use Touch ID or enter your password"
        }
        return (try? AttributedString(markdown: markdown)) ?? AttributedString(markdown)
    }
}

#if DEBUG
#Preview {
    VStack(spacing: 2) {
        AccessibilityGuideStepRow(number: 1, step: .clickAdd, isActive: false, choosesFromFilePanel: false)
        AccessibilityGuideStepRow(number: 2, step: .chooseApp, isActive: true, choosesFromFilePanel: false)
        AccessibilityGuideStepRow(number: 2, step: .chooseApp, isActive: true, choosesFromFilePanel: true)
        AccessibilityGuideStepRow(number: 4, step: .acknowledgeWarnings, isActive: false, choosesFromFilePanel: false)
    }
    .padding()
    .frame(width: 260)
}
#endif
