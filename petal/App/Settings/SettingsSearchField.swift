import SwiftUI

struct SettingsSearchField: View {
    let prompt: LocalizedStringKey
    @Binding var text: String
    var focusesOnAppear = false
    @FocusState private var isFocused: Bool

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField(prompt, text: $text)
                .textFieldStyle(.plain)
                .focused($isFocused)
                .onExitCommand {
                    text = ""
                    isFocused = false
                }
            if !text.isEmpty {
                Button {
                    text = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear")
                .transition(.scale.combined(with: .opacity))
            }
        }
        .padding(.horizontal, 14)
        .frame(height: 40)
        .settingsGlass(in: .capsule, interactive: true)
        .background { findShortcut }
        .onAppear { if focusesOnAppear { isFocused = true } }
        .animation(.snappy(duration: 0.18), value: text.isEmpty)
    }

    private var findShortcut: some View {
        Button("Find") { isFocused = true }
            .keyboardShortcut("f", modifiers: .command)
            .opacity(0)
            .allowsHitTesting(false)
            .focusable(false)
            .accessibilityHidden(true)
    }
}
