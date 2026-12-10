import AppFeature
import Shared
import SwiftUI

struct DictionaryEntryRow: View {
    let entry: DictionaryEntry
    var focus: FocusState<DictionaryModel.Field?>.Binding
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
                "Written As",
                text: Binding(get: { entry.word }, set: onWordChanged),
                prompt: Text("Petal")
            )
            .focused(focus, equals: .word(entry.id))
            .fontWeight(.semibold)
            .accessibilityLabel("Written As")

            DictionaryKeyHint(
                title: "Delete",
                keys: ["⌘", "⌫"],
                style: .destructive,
                shortcut: isActive ? KeyboardShortcut(.delete, modifiers: .command) : nil,
                action: onDelete
            )
            .frame(width: DictionaryLayout.accessoryWidth, alignment: .trailing)
            .opacity(isActive || isHovering ? 1 : 0)
            .accessibilityLabel("Delete \(entry.word)")
        }
        .textFieldStyle(.plain)
        .autocorrectionDisabled()
        .padding(.leading, 14)
        .padding(.trailing, DictionaryLayout.trailingInset)
        .frame(height: 40)
        .contentShape(.rect)
        .dictionaryRowHighlight(isActive)
        .onHover { isHovering = $0 }
        .animation(.easeOut(duration: 0.12), value: isHovering)
    }

    private var isActive: Bool {
        focus.wrappedValue == .heard(entry.id) || focus.wrappedValue == .word(entry.id)
    }
}
