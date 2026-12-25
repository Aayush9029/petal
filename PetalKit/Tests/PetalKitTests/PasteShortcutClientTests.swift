import Carbon.HIToolbox
import KeyboardShortcuts
import Shared
@testable import ShortcutClient
import Testing

@MainActor
struct PasteShortcutClientTests {
    private static let pasteOnOptionSpace = KeyboardShortcuts.Shortcut(carbonKeyCode: kVK_Space, carbonModifiers: optionKey)

    @Test(arguments: [
        ModifierSet(option: .either), ModifierSet(option: .right), ModifierSet(option: .left),
        ModifierSet(option: .either, function: true), ModifierSet(option: .right, function: true),
    ])
    func `a dictation chord with the paste shortcut's key and groups conflicts, whatever its sides and Fn`(modifiers: ModifierSet) {
        let dictation = ShortcutSetting.on(.chord(KeyChord(modifiers: modifiers, key: key(kVK_Space))))

        #expect(dictation.conflicts(with: Self.pasteOnOptionSpace))
    }

    @Test(arguments: [
        ShortcutSetting.on(.chord(KeyChord(modifiers: ModifierSet(option: .either, shift: .either), key: key(kVK_Space)))),
        .on(.chord(KeyChord(modifiers: ModifierSet(option: .right, command: .left), key: key(kVK_Space)))),
        .on(.chord(KeyChord(modifiers: ModifierSet(option: .either), key: key(kVK_ANSI_V)))),
        .on(.chord(KeyChord(modifiers: ModifierSet(option: .either), key: nil)!)),
        .on(.doubleTap(.modifier(.option, .either))),
        .on(.doubleTap(.key(key(kVK_Space)))),
        .off,
    ])
    func `a dictation shortcut with another key or other groups leaves the paste shortcut alone`(dictation: ShortcutSetting) {
        #expect(!dictation.conflicts(with: Self.pasteOnOptionSpace))
    }

    @Test
    func `a double-tap of a key conflicts with a paste shortcut on that key alone, whatever Fn does`() {
        let pasteOnF13 = KeyboardShortcuts.Shortcut(carbonKeyCode: kVK_F13)

        #expect(ShortcutSetting.on(.doubleTap(.key(key(kVK_F13)))).conflicts(with: pasteOnF13))
        #expect(ShortcutSetting.on(.chord(KeyChord(modifiers: ModifierSet(function: true), key: key(kVK_F13))!)).conflicts(with: pasteOnF13))
        #expect(!ShortcutSetting.on(.doubleTap(.key(key(kVK_F14)))).conflicts(with: pasteOnF13))
    }
}

private func key(_ code: Int) -> KeyCode {
    KeyCode(rawValue: UInt16(code))!
}
