import SwiftUI

struct KeyboardKeyCap: View {
    let key: KeyboardKey
    let isHighlighted: Bool
    let size: CGSize

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isPulsing = false

    var body: some View {
        RoundedRectangle(cornerRadius: 6, style: .continuous)
            .fill(isHighlighted ? AnyShapeStyle(.primary) : AnyShapeStyle(.primary.opacity(0.08)))
            .overlay {
                Text(key.label)
                    .font(.system(size: key.label.count > 1 ? 8 : 10, weight: .medium, design: .rounded))
                    .foregroundStyle(isHighlighted ? AnyShapeStyle(.background) : AnyShapeStyle(.secondary))
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }
            .frame(width: size.width, height: size.height)
            .scaleEffect(isHighlighted ? 1.06 : 1)
            .shadow(color: .primary.opacity(isHighlighted ? (isPulsing ? 0.5 : 0.15) : 0), radius: isPulsing ? 10 : 4)
            .animation(.smooth(duration: 0.3), value: isHighlighted)
            .animation(isHighlighted && !reduceMotion ? .easeInOut(duration: 1.1).repeatForever(autoreverses: true) : .default, value: isPulsing)
            .onChange(of: isHighlighted, initial: true) { _, isHighlighted in
                isPulsing = isHighlighted && !reduceMotion
            }
    }
}
