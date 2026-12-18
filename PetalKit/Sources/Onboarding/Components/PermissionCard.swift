import Assets
import SwiftUI

struct PermissionCard: View {
    let illustration: Image
    let title: String
    let isGranted: Bool
    let onAllow: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            illustration
                .resizable()
                .scaledToFit()
                .frame(height: 104)

            Text(title)
                .font(.headline)

            status
        }
        .frame(maxWidth: .infinity)
        .padding(16)
        .onboardingCard(cornerRadius: 20)
        .animation(.smooth(duration: 0.3), value: isGranted)
    }

    @ViewBuilder
    private var status: some View {
        if isGranted {
            Label("Allowed", systemImage: "checkmark")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
                .frame(minHeight: 28)
                .transition(.scale(scale: 0.25).combined(with: .opacity))
        } else {
            Button("Allow", action: onAllow)
                .buttonStyle(OnboardingInlineButtonStyle())
                .transition(.opacity)
        }
    }
}

#Preview {
    HStack(spacing: 12) {
        PermissionCard(illustration: .onboardingPermissionMicrophone, title: "Microphone", isGranted: false) {}
        PermissionCard(illustration: .onboardingPermissionAccessibility, title: "Accessibility", isGranted: true) {}
    }
    .padding()
    .frame(width: 620)
}
