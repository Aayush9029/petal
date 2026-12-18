import SwiftUI

struct OnboardingPageTransition: Transition {
    let reduceMotion: Bool

    func body(content: Content, phase: TransitionPhase) -> some View {
        content
            .opacity(phase.isIdentity ? 1 : 0)
            .blur(radius: phase.isIdentity || reduceMotion ? 0 : 8)
            .scaleEffect(phase == .willAppear && !reduceMotion ? 0.98 : 1)
    }
}
