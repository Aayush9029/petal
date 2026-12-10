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

            DictionaryKeyHint(hint: hint, action: onAdd)
                .frame(width: DictionaryLayout.accessoryWidth, alignment: .trailing)
        }
        .textFieldStyle(.plain)
        .autocorrectionDisabled()
        .padding(.leading, 14)
        .padding(.trailing, DictionaryLayout.trailingInset)
        .frame(height: 44)
    }
}
