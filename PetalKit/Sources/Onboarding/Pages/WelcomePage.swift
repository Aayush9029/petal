import SwiftUI

struct WelcomePage: View {
    let model: OnboardingModel

    var body: some View {
        VStack(spacing: 28) {
            PetalMark()
                .frame(width: 112)

            OnboardingHeader(
                title: "Welcome to Petal",
                description: "Speak in any app, and Petal types what you say."
            )
            .onboardingEntrance(beat: 1)
        }
        .task { await model.welcomeAppeared() }
    }
}

#Preview("Welcome") {
    OnboardingView(model: .makePreview(page: .welcome))
}
