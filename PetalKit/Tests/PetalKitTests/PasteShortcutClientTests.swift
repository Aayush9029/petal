import Carbon.HIToolbox
import KeyboardShortcuts
import Shared
@testable import ShortcutClient
import Testing

@MainActor
struct PasteShortcutClientTests {
    @Test
    func `conflict detection matches paste shortcuts regardless of side and Fn and catches key double-taps`() {
        let pasteOnOptionSpace = KeyboardShortcuts.Shortcut(carbonKeyCode: kVK_Space, carbonModifiers: optionKey)
        for modifiers in [
            ModifierSet(option: .either), ModifierSet(option: .right), ModifierSet(option: .left),
            ModifierSet(option: .either, function: true), ModifierSet(option: .right, function: true),
        ] {
            let dictation = ShortcutSetting.on(.chord(KeyChord(modifiers: modifiers, key: key(kVK_Space))))
            #expect(dictation.conflicts(with: pasteOnOptionSpace))
        }

        let nonConflicting: [ShortcutSetting] = [
            .on(.chord(KeyChord(modifiers: ModifierSet(option: .either, shift: .either), key: key(kVK_Space)))),
            .on(.chord(KeyChord(modifiers: ModifierSet(option: .right, command: .left), key: key(kVK_Space)))),
            .on(.chord(KeyChord(modifiers: ModifierSet(option: .either), key: key(kVK_ANSI_V)))),
            .on(.chord(KeyChord(modifiers: ModifierSet(option: .either), key: nil)!)),
            .on(.doubleTap(.modifier(.option, .either))),
            .on(.doubleTap(.key(key(kVK_Space)))),
            .off,
        ]
        for dictation in nonConflicting {
            #expect(!dictation.conflicts(with: pasteOnOptionSpace))
        }

        let pasteOnF13 = KeyboardShortcuts.Shortcut(carbonKeyCode: kVK_F13)
        #expect(ShortcutSetting.on(.doubleTap(.key(key(kVK_F13)))).conflicts(with: pasteOnF13))
        #expect(ShortcutSetting.on(.chord(KeyChord(modifiers: ModifierSet(function: true), key: key(kVK_F13))!)).conflicts(with: pasteOnF13))
        #expect(!ShortcutSetting.on(.doubleTap(.key(key(kVK_F14)))).conflicts(with: pasteOnF13))
    }
}

private func key(_ code: Int) -> KeyCode {
    KeyCode(rawValue: UInt16(code))!
}
