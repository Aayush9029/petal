import SwiftUI

struct WelcomePage: View {
    let model: OnboardingModel

    var body: some View {
        Color.clear
            .frame(width: PetalBloomPainter.markSide, height: PetalBloomPainter.markSide)
            .background {
                PetalBloom()
                    .frame(width: 900, height: 900)
            }
            .overlay {
                OnboardingHeader(
                    title: "Welcome to Petal",
                    description: "Speak in any app, and Petal types what you say."
                )
                .fixedSize()
                .onboardingEntrance(delay: PetalBloomPainter.headerDelay)
                .offset(y: PetalBloomPainter.headerOffset)
            }
            .padding(.bottom, 68)
            .task { await model.welcomeAppeared() }
    }
}

#Preview("Welcome") {
    OnboardingView(model: .makePreview(page: .welcome))
}
