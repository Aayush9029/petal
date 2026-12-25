import SwiftUI

struct HistorySelectionBar: View {
    let count: Int
    let total: Int
    let onSelectAll: () -> Void
    let onCopy: () -> Void
    let onDelete: () -> Void
    let onDone: () -> Void
    @State private var isShowingCopyConfirmation = false

    var body: some View {
        HStack(spacing: 8) {
            Text("\(count) Selected")
                .font(.callout.weight(.semibold))
                .monospacedDigit()
                .contentTransition(.numericText(value: Double(count)))

            if count < total {
                Button("Select All", action: onSelectAll)
                    .buttonStyle(.plain)
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.tint)
            }

            Spacer(minLength: 0)

            Group {
                Button {
                    onCopy()
                    isShowingCopyConfirmation = true
                } label: {
                    Image(systemName: isShowingCopyConfirmation ? "checkmark" : "doc.on.doc")
                        .contentTransition(.symbolEffect(.replace))
                        .foregroundStyle(isShowingCopyConfirmation ? .green : .primary)
                        .modifier(HistoryCardActionBackground())
                }
                .keyboardShortcut("c", modifiers: .command)
                .help("Copy the selected text")
                .accessibilityLabel("Copy")

                Button(action: onDelete) {
                    Image(systemName: "trash")
                        .foregroundStyle(.red)
                        .modifier(HistoryCardActionBackground())
                }
                .keyboardShortcut(.backspace, modifiers: .command)
                .help("Delete the selected recordings")
                .accessibilityLabel("Delete")
            }
            .buttonStyle(.plain)
            .disabled(count == 0)
            .opacity(count == 0 ? 0.4 : 1)

            Button("Done", action: onDone)
                .buttonStyle(.plain)
                .font(.callout.weight(.semibold))
                .padding(.horizontal, 12)
                .frame(height: 28)
                .background(Color.primary.opacity(0.1), in: .capsule)
                .contentShape(.capsule)
                .keyboardShortcut(.cancelAction)
        }
        .padding(.leading, 16)
        .padding(.trailing, 6)
        .frame(height: 40)
        .settingsGlass(in: .capsule, interactive: true)
        .animation(.snappy(duration: 0.18), value: isShowingCopyConfirmation)
        .task(id: isShowingCopyConfirmation) {
            guard isShowingCopyConfirmation else { return }
            try? await Task.sleep(for: .seconds(1.2))
            guard !Task.isCancelled else { return }
            isShowingCopyConfirmation = false
        }
    }
}

#Preview {
    VStack(spacing: 16) {
        HistorySelectionBar(count: 3, total: 12, onSelectAll: {}, onCopy: {}, onDelete: {}, onDone: {})
        HistorySelectionBar(count: 0, total: 12, onSelectAll: {}, onCopy: {}, onDelete: {}, onDone: {})
        HistorySelectionBar(count: 128, total: 128, onSelectAll: {}, onCopy: {}, onDelete: {}, onDone: {})
    }
    .frame(width: 360)
    .padding()
}
