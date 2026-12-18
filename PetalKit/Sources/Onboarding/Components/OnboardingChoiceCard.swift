import Assets
import SwiftUI

struct OnboardingChoiceCard<Accessory: View>: View {
    var illustration: Image
    var axis: Axis = .vertical
    var title: String
    var description: String?
    var recommended = false
    var isSelected: Bool
    var onSelect: () -> Void
    @ViewBuilder var accessory: Accessory

    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovering = false

    var body: some View {
        layout {
            illustration
                .resizable()
                .scaledToFit()
                .frame(width: axis == .horizontal ? 150 : nil, height: axis == .horizontal ? 76 : 96)
                .allowsHitTesting(false)

            VStack(alignment: axis == .horizontal ? .leading : .center, spacing: 4) {
                titleRow
                    .allowsHitTesting(false)
                detail
            }
            .frame(maxWidth: .infinity, alignment: axis == .horizontal ? .leading : .center)
        }
        .padding(14)
        .background {
            Button(action: onSelect) {
                Color.clear.contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(title)
            .accessibilityAddTraits(isSelected ? .isSelected : [])
        }
        .onboardingCard(cornerRadius: 20, isSelected: isSelected)
        .opacity(isEnabled ? 1 : 0.4)
        .scaleEffect(isHovering && isEnabled ? 1.02 : 1.0)
        .animation(.easeOut(duration: 0.2), value: isHovering)
        .onHover { isHovering = $0 }
    }

    private var layout: AnyLayout {
        axis == .horizontal ? AnyLayout(HStackLayout(spacing: 14)) : AnyLayout(VStackLayout(spacing: 12))
    }

    private var titleRow: some View {
        HStack(spacing: 4) {
            Text(title)
                .font(.headline)
                .lineLimit(1)
                .minimumScaleFactor(0.85)

            if recommended {
                Image(systemName: "star.fill")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("Recommended")
            }
        }
    }

    @ViewBuilder
    private var detail: some View {
        if Accessory.self != EmptyView.self {
            accessory
        } else if let description {
            Text(description)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .frame(minHeight: 28)
                .allowsHitTesting(false)
        }
    }
}

extension OnboardingChoiceCard where Accessory == EmptyView {
    init(
        illustration: Image,
        axis: Axis = .vertical,
        title: String,
        description: String? = nil,
        recommended: Bool = false,
        isSelected: Bool,
        onSelect: @escaping () -> Void
    ) {
        self.init(
            illustration: illustration,
            axis: axis,
            title: title,
            description: description,
            recommended: recommended,
            isSelected: isSelected,
            onSelect: onSelect
        ) { EmptyView() }
    }
}

#Preview {
    VStack(spacing: 12) {
        HStack(spacing: 12) {
            OnboardingChoiceCard(illustration: .onboardingHistoryEverything, title: "Transcripts and Audio", isSelected: true) {}
            OnboardingChoiceCard(illustration: .onboardingHistoryNothing, title: "Nothing", isSelected: false) {}
        }
        OnboardingChoiceCard(
            illustration: .onboardingCleanupPetalW1,
            axis: .horizontal,
            title: "Petal W1",
            description: "Condenses rambling.",
            recommended: true,
            isSelected: false
        ) {}
    }
    .frame(width: 480)
    .padding()
}
