import SwiftUI

struct PermissionCard: View {
    let scene: OnboardingScene
    let title: String
    let isGranted: Bool
    var isRequesting = false
    let onAllow: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            OnboardingIllustration(scene: scene)
                .frame(width: 180, height: 104)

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
            Label("Done", systemImage: "checkmark")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
                .frame(minHeight: 28)
                .transition(.scale(scale: 0.25).combined(with: .opacity))
        } else {
            Button(isRequesting ? "Open System Settings" : "Allow", action: onAllow)
                .buttonStyle(OnboardingInlineButtonStyle())
                .transition(.opacity)
        }
    }
}

#Preview {
    HStack(spacing: 12) {
        PermissionCard(scene: .microphone, title: "Microphone", isGranted: false) {}
        PermissionCard(scene: .accessibility, title: "Accessibility", isGranted: true) {}
    }
    .padding()
    .frame(width: 620)
}
