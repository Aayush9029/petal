import SwiftUI

/// An isometric line drawing that explains one choice. It moves unless Reduce Motion is on.
struct OnboardingIllustration: View {
    let scene: OnboardingScene

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var start = Date.now

    var body: some View {
        TimelineView(.animation(paused: reduceMotion)) { timeline in
            Canvas { context, size in
                let painter = IsoPainter(
                    projection: .fitting(IsoPainter.bounds(of: scene), in: size),
                    palette: colorScheme == .dark ? .dark : .light,
                    time: reduceMotion ? 0 : max(timeline.date.timeIntervalSince(start), 0.001)
                )
                painter.draw(scene, in: &context)
            }
        }
        .onAppear { start = .now }
        .accessibilityHidden(true)
    }
}

#Preview {
    VStack(spacing: 16) {
        HStack(spacing: 16) {
            OnboardingIllustration(scene: .history(transcript: true, audio: true))
            OnboardingIllustration(scene: .history(transcript: true, audio: false))
            OnboardingIllustration(scene: .history(transcript: false, audio: false))
        }
        HStack(spacing: 16) {
            OnboardingIllustration(scene: .cleanupPetalW1)
            OnboardingIllustration(scene: .cleanupAppleIntelligence)
            OnboardingIllustration(scene: .cleanupCloud)
            OnboardingIllustration(scene: .cleanupOff)
        }
        HStack(spacing: 16) {
            OnboardingIllustration(scene: .microphone)
            OnboardingIllustration(scene: .accessibility)
        }
    }
    .frame(width: 760, height: 400)
    .padding()
}
