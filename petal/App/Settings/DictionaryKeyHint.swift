import SwiftUI

struct DictionaryKeyHint: View {
    enum Style {
        case plain, prominent, destructive
    }

    let title: LocalizedStringKey
    let keys: [String]
    var style: Style = .plain
    let shortcut: KeyboardShortcut?
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 7) {
                Text(title)
                HStack(spacing: 3) {
                    ForEach(keys, id: \.self) { Text($0) }
                }
                .opacity(0.75)
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(foreground)
            .padding(.horizontal, 10)
            .frame(height: 26)
            .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .settingsGlass(in: .capsule, tint: style == .prominent ? .accentColor : nil, interactive: true)
        .keyboardShortcut(shortcut)
        .fixedSize()
    }

    private var foreground: AnyShapeStyle {
        switch style {
        case .plain: AnyShapeStyle(.secondary)
        case .prominent: AnyShapeStyle(.white)
        case .destructive: AnyShapeStyle(.red)
        }
    }
}
