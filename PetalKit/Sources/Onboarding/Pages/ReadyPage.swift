import SwiftUI

struct ReadyPage: View {
    let model: OnboardingModel

    var body: some View {
        VStack(spacing: 28) {
            PetalMark()
                .frame(width: 112)

            OnboardingHeader(
                title: "Petal Is Ready",
                description: "Press \(model.shortcutLabel) in any app, then start talking."
            )
            .onboardingEntrance(beat: 1)
        }
    }
}

#Preview("Ready") {
    OnboardingView(model: .makePreview(page: .ready))
}
