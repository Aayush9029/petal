import ShortcutClient
import SwiftUI

struct ShortcutPage: View {
    @Bindable var model: OnboardingModel

    var body: some View {
        VStack(spacing: 24) {
            OnboardingHeader(
                title: "Choose Your Shortcut",
                description: "Hold it while you talk, or press it to start and stop."
            )
            .onboardingEntrance()

            VStack(spacing: 20) {
                ShortcutKeyboard(trigger: model.shortcutTrigger)
                    .padding(16)
                    .onboardingCard(cornerRadius: 20)

                ShortcutRecorder(setting: $model.shortcut, suspend: { model.suspendShortcuts?() })
                    .scaleEffect(1.5)
                    .frame(height: 44)
            }
            .onboardingEntrance(beat: 1)
        }
    }
}

#Preview("Shortcut") {
    OnboardingView(model: .makePreview(page: .shortcut))
}
