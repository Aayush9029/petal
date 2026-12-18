import Assets
import SwiftUI

struct PermissionsPage: View {
    let model: OnboardingModel

    var body: some View {
        VStack(spacing: 28) {
            OnboardingHeader(
                title: "Allow Petal to Listen and Paste",
                description: hint ?? "Petal needs both to work."
            )
            .onboardingEntrance()

            HStack(spacing: 12) {
                PermissionCard(
                    illustration: .onboardingPermissionMicrophone,
                    title: "Microphone",
                    isGranted: model.microphoneAuthorized
                ) { Task { await model.microphonePermissionButtonTapped() } }

                PermissionCard(
                    illustration: .onboardingPermissionAccessibility,
                    title: "Accessibility",
                    isGranted: model.accessibilityAuthorized
                ) { Task { await model.accessibilityPermissionButtonTapped() } }
            }
            .frame(maxWidth: 620)
            .onboardingEntrance(beat: 1)
        }
        .animation(.smooth(duration: 0.25), value: hint)
    }

    private var hint: String? {
        model.permissionsGranted ? nil : model.lastError
    }
}

#Preview("Permissions - Pending") {
    OnboardingView(model: .makePreview(page: .permissions) { model in
        model.microphonePermissionState = .notDetermined
        model.accessibilityAuthorized = false
    })
}

#Preview("Permissions - Microphone Allowed") {
    OnboardingView(model: .makePreview(page: .permissions) { model in
        model.accessibilityAuthorized = false
    })
}

#Preview("Permissions - Allowed") {
    OnboardingView(model: .makePreview(page: .permissions))
}
