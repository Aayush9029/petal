import ShortcutClient
import SwiftUI
import UI

struct ShortcutPage: View {
    @Bindable var model: OnboardingModel
    @State private var isAnimating = false

    var body: some View {
        VStack(spacing: 28) {
            OnboardingHeader(
                symbol: "keyboard",
                title: "Record a Shortcut",
                description: "Click Record, then press your shortcut once. It can be a single key such as fn, a key combo such as ⌥Space, or a key pressed twice. By default, hold the shortcut and release it, or tap it to start and tap again to stop. You can change this in Settings.",
                layout: .vertical
            )
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .slideIn(active: isAnimating, delay: 0.25)

            Spacer()

            ShortcutRecorder(setting: $model.shortcut, suspend: { model.suspendShortcuts?() })
                .scaleEffect(2.0)
                .slideIn(active: isAnimating, delay: 0.5)

            Spacer()
        }
        .onAppear { isAnimating = true }
    }
}

#Preview("Shortcut") {
    OnboardingView(model: .makePreview(page: .shortcut))
}
