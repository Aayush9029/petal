import Shared
import ShortcutClient
import SwiftUI

struct ShortcutKeyboard: View {
    let trigger: ShortcutTrigger?

    private let unit: CGFloat = 28
    private let gap: CGFloat = 4

    var body: some View {
        VStack(spacing: gap) {
            row(KeyboardLayout.functionRow, height: unit * 0.6)

            ForEach(KeyboardLayout.rows.indices, id: \.self) { index in
                row(KeyboardLayout.rows[index], height: unit)
            }
        }
        .accessibilityElement()
        .accessibilityLabel("Keyboard")
        .accessibilityValue(trigger?.keyCaps.joined(separator: " ") ?? "No shortcut")
    }

    private func row(_ keys: [KeyboardKey], height: CGFloat) -> some View {
        HStack(spacing: gap) {
            ForEach(keys) { key in
                KeyboardKeyCap(
                    key: key,
                    isHighlighted: chord.map(key.isPart) ?? false,
                    size: CGSize(width: key.units * (unit + gap) - gap, height: height)
                )
            }
        }
    }

    private var chord: KeyChord? {
        switch trigger {
        case let .chord(chord): chord
        case let .doubleTap(key): key.chord
        case nil: nil
        }
    }
}

#Preview {
    VStack(spacing: 24) {
        ShortcutKeyboard(trigger: .chord(KeyChord(modifiers: ModifierSet(option: .either), key: KeyCode(rawValue: 49)!)))
        ShortcutKeyboard(trigger: .doubleTap(.function))
    }
    .padding()
}
