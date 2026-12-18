import SwiftUI
import UI

struct OnboardingCardSurface: ViewModifier {
    let cornerRadius: CGFloat
    let isSelected: Bool

    func body(content: Content) -> some View {
        content
            .background {
                if isSelected {
                    shape.fill(.primary.opacity(0.1))
                }
            }
            .petalGlass(cornerRadius: cornerRadius)
            .overlay {
                shape.strokeBorder(.primary.opacity(isSelected ? 0.8 : 0), lineWidth: 1.5)
            }
            .contentShape(.rect(cornerRadius: cornerRadius))
            .animation(.smooth(duration: 0.2), value: isSelected)
    }

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
    }
}

extension View {
    func onboardingCard(cornerRadius: CGFloat, isSelected: Bool = false) -> some View {
        modifier(OnboardingCardSurface(cornerRadius: cornerRadius, isSelected: isSelected))
    }
}
