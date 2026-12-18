import SwiftUI

struct OnboardingInlineButtonStyle: ButtonStyle {
    var isCompact = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(isCompact ? .caption.weight(.semibold) : .subheadline.weight(.semibold))
            .padding(.horizontal, isCompact ? 10 : 14)
            .frame(minHeight: isCompact ? 22 : 28)
            .background(.primary.opacity(configuration.isPressed ? 0.2 : 0.12), in: .capsule)
            .contentShape(.capsule)
            .scaleEffect(configuration.isPressed ? 0.96 : 1)
            .animation(.easeOut(duration: 0.15), value: configuration.isPressed)
    }
}
