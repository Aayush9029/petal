import AppFeature
import SwiftUI

struct DictionaryKeyHint: View {
    let hint: DictionaryModel.DraftHint
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                switch hint {
                case .tab:
                    Text("tab")
                    Image(systemName: "arrow.right.to.line")
                case .add:
                    Image(systemName: "plus")
                    Text("⌘↩")
                }
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(isProminent ? AnyShapeStyle(.white) : AnyShapeStyle(.secondary))
            .padding(.horizontal, 10)
            .frame(height: 26)
            .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .settingsGlass(in: .capsule, tint: isProminent ? .accentColor : nil, interactive: true)
        .keyboardShortcut(.return, modifiers: .command)
        .animation(.snappy(duration: 0.18), value: hint)
        .help(hint == .tab ? "Press Tab to type the written word" : "Add Word (⌘↩)")
        .accessibilityLabel(hint == .tab ? "Next Field" : "Add Word")
    }

    private var isProminent: Bool {
        hint == .add(enabled: true)
    }
}
