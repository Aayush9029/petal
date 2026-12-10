import AppFeature
import SwiftUI

struct DictionaryDraftRow: View {
    @Binding var heard: String
    @Binding var word: String
    let hint: DictionaryModel.DraftHint
    var focus: FocusState<DictionaryModel.Field?>.Binding
    let onAdd: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            TextField("Heard", text: $heard, prompt: Text("Heard"))
                .focused(focus, equals: .draftHeard)
                .accessibilityLabel("Heard")

            Image(systemName: "arrow.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)

            TextField("Written As", text: $word, prompt: Text("Written as"))
                .focused(focus, equals: .draftWord)
                .fontWeight(.semibold)
                .accessibilityLabel("Written As")

            hintButton
                .frame(width: DictionaryLayout.accessoryWidth, alignment: .trailing)
        }
        .textFieldStyle(.plain)
        .autocorrectionDisabled()
        .padding(.leading, 14)
        .padding(.trailing, DictionaryLayout.trailingInset)
        .frame(height: 44)
        .dictionaryRowHighlight(isActive)
        .animation(.snappy(duration: 0.18), value: hint)
    }

    private var isActive: Bool {
        focus.wrappedValue == .draftHeard || focus.wrappedValue == .draftWord
    }

    @ViewBuilder
    private var hintButton: some View {
        let shortcut = KeyboardShortcut(.return, modifiers: .command)
        switch hint {
        case .tab:
            DictionaryKeyHint(title: "Next", keys: ["⇥"], shortcut: shortcut, action: onAdd)
                .help("Press Tab to type the written word")
        case let .add(enabled):
            DictionaryKeyHint(title: "Add", keys: ["⌘", "↩"], style: enabled ? .prominent : .plain, shortcut: shortcut, action: onAdd)
                .help("Add Word")
        }
    }
}
