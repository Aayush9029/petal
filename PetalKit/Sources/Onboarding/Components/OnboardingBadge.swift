import SwiftUI

struct OnboardingBadge: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(.primary.opacity(0.08), in: .capsule)
    }
}

#Preview {
    HStack {
        OnboardingBadge(text: "EN")
        OnboardingBadge(text: "99 languages")
    }
    .padding()
}
