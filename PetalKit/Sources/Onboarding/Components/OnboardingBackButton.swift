import SwiftUI
import UI

struct OnboardingBackButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "chevron.left")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 36, height: 36)
                .petalGlass(cornerRadius: 18)
                .contentShape(.circle)
        }
        .buttonStyle(PressScaleButtonStyle())
        .help("Back")
        .accessibilityLabel("Back")
    }
}
