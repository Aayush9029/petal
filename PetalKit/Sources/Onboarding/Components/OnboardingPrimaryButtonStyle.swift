import SwiftUI

struct OnboardingPrimaryButtonStyle: ButtonStyle {
    @Environment(\.colorScheme) private var colorScheme

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.headline)
            .foregroundStyle(colorScheme == .dark ? .black : .white)
            .contentTransition(.interpolate)
            .padding(.horizontal, 20)
            .frame(minWidth: 104, minHeight: 36)
            .background(colorScheme == .dark ? .white : .black, in: .capsule)
            .contentShape(.capsule)
            .scaleEffect(configuration.isPressed ? 0.96 : 1)
            .animation(.easeOut(duration: 0.15), value: configuration.isPressed)
    }
}
