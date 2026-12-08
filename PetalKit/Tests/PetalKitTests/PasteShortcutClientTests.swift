import Carbon.HIToolbox
import KeyboardShortcuts
@testable import Shared
import Testing

@MainActor
struct PasteShortcutClientTests {
    @Test
    func `the dictation shortcut conflicts with a paste shortcut only when both are the same hot key`() {
        let optionSpace = ShortcutSetting.on(.chord(KeyChord(modifiers: ModifierSet(option: .either), key: key(kVK_Space))))

        #expect(optionSpace.conflicts(with: KeyboardShortcuts.Shortcut(carbonKeyCode: kVK_Space, carbonModifiers: optionKey)))
        #expect(!optionSpace.conflicts(with: KeyboardShortcuts.Shortcut(carbonKeyCode: kVK_Space, carbonModifiers: optionKey | shiftKey)))
        #expect(!optionSpace.conflicts(with: KeyboardShortcuts.Shortcut(carbonKeyCode: kVK_ANSI_V, carbonModifiers: optionKey)))
        #expect(!ShortcutSetting.on(.doubleTap(.key(key(kVK_Space)))).conflicts(with: KeyboardShortcuts.Shortcut(carbonKeyCode: kVK_Space)))
        #expect(!ShortcutSetting.off.conflicts(with: KeyboardShortcuts.Shortcut(carbonKeyCode: kVK_Space, carbonModifiers: optionKey)))
    }

    @Test
    func `a right-side chord is served by the event tap, so it leaves the paste hot key on the same keys alone`() {
        let rightOptionSpace = ShortcutSetting.on(.chord(KeyChord(modifiers: ModifierSet(option: .right), key: key(kVK_Space))))

        #expect(!rightOptionSpace.conflicts(with: KeyboardShortcuts.Shortcut(carbonKeyCode: kVK_Space, carbonModifiers: optionKey)))
    }
}

private func key(_ code: Int) -> KeyCode {
    KeyCode(rawValue: UInt16(code))!
}
