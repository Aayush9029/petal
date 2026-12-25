import AppFeature
import SwiftUI

struct TranscriptRow: View {
    private static let iconButtonSize: CGFloat = 26
    private static let cornerRadius: CGFloat = 6

    let entry: MenuBarContentViewModel.HistoryMenuItem
    let copy: () -> Void
    let delete: () -> Void

    @State private var isHovering = false
    @State private var didCopy = false
    @State private var isConfirmingDelete = false

    var body: some View {
        Button(action: copyTapped) {
            Text(entry.title)
                .font(.system(size: 13))
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityHint("Copies this transcript")
        .accessibilityAction(named: "Delete", delete)
        .overlay(alignment: .trailing) {
            if actionsAreVisible {
                actions
                    .transition(.opacity.combined(with: .move(edge: .trailing)))
            }
        }
        .background(isHovering ? Color.primary.opacity(0.08) : .clear, in: .rect(cornerRadius: Self.cornerRadius))
        .clipShape(.rect(cornerRadius: Self.cornerRadius, style: .continuous))
        .animation(.snappy(duration: 0.15), value: actionsAreVisible)
        .animation(.snappy(duration: 0.18), value: isConfirmingDelete)
        .animation(.snappy(duration: 0.18), value: didCopy)
        .onHover { isHovering in
            self.isHovering = isHovering
            if !isHovering { isConfirmingDelete = false }
        }
        .task(id: didCopy) {
            guard didCopy else { return }
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            didCopy = false
        }
    }

    private func copyTapped() {
        copy()
        didCopy = true
    }

    private var actionsAreVisible: Bool {
        isHovering || didCopy
    }

    private var actions: some View {
        HStack(spacing: 2) {
            if isConfirmingDelete {
                Button("Delete", role: .destructive, action: delete)
                    .buttonStyle(.plain)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .frame(height: 22)
                    .background(Color.red.gradient, in: .capsule)
                    .contentShape(.capsule)
                    .transition(.opacity.combined(with: .scale(scale: 0.9, anchor: .trailing)))
            } else {
                TranscriptRowIcon(
                    symbol: didCopy ? "checkmark" : "doc.on.doc",
                    title: didCopy ? "Copied" : "Copy Transcript",
                    tint: didCopy ? .green : .primary,
                    isHighlighted: didCopy,
                    size: Self.iconButtonSize,
                    action: copyTapped
                )
                TranscriptRowIcon(symbol: "trash", title: "Delete Transcript", tint: .red, size: Self.iconButtonSize) {
                    isConfirmingDelete = true
                }
            }
        }
        .padding(.leading, 44)
        .padding(.trailing, 6)
        .frame(maxHeight: .infinity)
        .background {
            Rectangle()
                .fill(.thinMaterial)
                .mask {
                    LinearGradient(
                        stops: [
                            .init(color: .clear, location: 0),
                            .init(color: .white.opacity(0.9), location: 0.4),
                            .init(color: .white, location: 1),
                        ],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                }
                .allowsHitTesting(false)
        }
    }
}

private struct TranscriptRowIcon: View {
    let symbol: String
    let title: String
    let tint: Color
    var isHighlighted = false
    let size: CGFloat
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(title, systemImage: symbol, action: action)
            .labelStyle(.iconOnly)
            .symbolVariant(isHovering ? .fill : .none)
            .contentTransition(.symbolEffect(.replace))
            .buttonStyle(.plain)
            .font(.callout.weight(.semibold))
            .foregroundStyle(isHovering || isHighlighted ? AnyShapeStyle(tint) : AnyShapeStyle(.secondary))
            .frame(width: size, height: size)
            .contentShape(.rect)
            .help(title)
            .onHover { isHovering = $0 }
            .animation(.snappy(duration: 0.15), value: isHovering)
    }
}
