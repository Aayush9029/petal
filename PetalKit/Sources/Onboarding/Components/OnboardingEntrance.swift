import SwiftUI

struct OnboardingEntrance: ViewModifier {
    let beat: Int

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isVisible = false

    func body(content: Content) -> some View {
        content
            .opacity(isVisible ? 1 : 0)
            .blur(radius: isVisible || reduceMotion ? 0 : 4)
            .offset(y: isVisible || reduceMotion ? 0 : 10)
            .animation(.smooth(duration: 0.5).delay(0.1 + Double(beat) * 0.08), value: isVisible)
            .onAppear { isVisible = true }
    }
}

extension View {
    func onboardingEntrance(beat: Int = 0) -> some View {
        modifier(OnboardingEntrance(beat: beat))
    }
}
