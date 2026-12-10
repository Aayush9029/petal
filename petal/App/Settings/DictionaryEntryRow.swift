import Shared
import SwiftUI

struct DictionaryEntryRow: View {
    let entry: DictionaryEntry
    var focus: FocusState<DictionaryField?>.Binding
    let onHeardChanged: (String) -> Void
    let onWordChanged: (String) -> Void
    let onDelete: () -> Void
    @State private var isHovering = false

    var body: some View {
        HStack(spacing: 10) {
            TextField(
                "Heard",
                text: Binding(get: { entry.soundsLike }, set: onHeardChanged),
                prompt: Text("pedal, peddle")
            )
            .focused(focus, equals: .heard(entry.id))
            .foregroundStyle(.secondary)
            .accessibilityLabel("Heard")

            Image(systemName: "arrow.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)

            TextField(
                "Written",
                text: Binding(get: { entry.word }, set: onWordChanged),
                prompt: Text("Petal")
            )
            .focused(focus, equals: .word(entry.id))
            .fontWeight(.semibold)
            .accessibilityLabel("Written")

            Button(action: onDelete) {
                Image(systemName: "minus.circle.fill")
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(.red)
            }
            .buttonStyle(.borderless)
            .opacity(isHovering ? 1 : 0)
            .help("Delete")
            .accessibilityLabel("Delete \(entry.word)")
        }
        .textFieldStyle(.plain)
        .autocorrectionDisabled()
        .padding(.horizontal, 14)
        .frame(height: 40)
        .contentShape(.rect)
        .onHover { isHovering = $0 }
        .animation(.easeOut(duration: 0.12), value: isHovering)
    }
}
