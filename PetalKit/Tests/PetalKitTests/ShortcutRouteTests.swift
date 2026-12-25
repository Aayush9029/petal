import Carbon.HIToolbox
@testable import Shared
import ShortcutClient
import Testing

struct ShortcutRouteTests {
    @Test(arguments: [
        (ModifierSet(option: .either), kVK_Space, optionKey),
        (ModifierSet(option: .either, shift: .either), kVK_Space, optionKey | shiftKey),
        (ModifierSet(control: .either, option: .either, shift: .either, command: .either), kVK_ANSI_D, controlKey | optionKey | shiftKey | cmdKey),
        (ModifierSet(command: .either), kVK_F5, cmdKey),
        (ModifierSet(), kVK_F13, 0),
        (ModifierSet(), kVK_ANSI_KeypadEnter, 0),
    ])
    func `one press of a key with either-side modifiers is a hot key`(modifiers: ModifierSet, key: Int, carbonModifiers: Int) {
        let trigger = ShortcutTrigger.chord(KeyChord(modifiers: modifiers, key: Self.key(key)))

        #expect(trigger.route == .hotKey(carbonKeyCode: key, carbonModifiers: carbonModifiers))
    }

    @Test(arguments: [
        ShortcutTrigger.chord(KeyChord(modifiers: ModifierSet(option: .right), key: key(kVK_Space))),
        .chord(KeyChord(modifiers: ModifierSet(option: .either, command: .left), key: key(kVK_Space))),
        .chord(KeyChord(modifiers: ModifierSet(function: true), key: key(kVK_Space))),
        .chord(KeyChord(modifiers: ModifierSet(option: .either, function: true), key: key(kVK_ANSI_A))),
        SingleKey.function.asChord,
        SingleKey.modifier(.command, .right).asChord,
        SingleKey.modifier(.option, .either).asChord,
        .chord(KeyChord(modifiers: ModifierSet(control: .either, option: .either), key: nil)!),
        .doubleTap(.modifier(.option, .either)),
        .doubleTap(.function),
        .doubleTap(.key(key(kVK_ANSI_A))),
        .doubleTap(.key(key(kVK_F13))),
    ])
    func `a named side, Fn, a chord with no key and a double-tap need the event tap`(trigger: ShortcutTrigger) {
        #expect(trigger.route == .eventTap)
    }

    @Test(arguments: [
        (kVK_Space, optionKey),
        (kVK_F5, cmdKey),
        (kVK_ANSI_D, cmdKey | shiftKey | optionKey | controlKey),
        (kVK_F13, 0),
        (kVK_UpArrow, controlKey | optionKey),
    ])
    func `a combo stored by an older release keeps the hot key it had`(keyCode: Int, carbonModifiers: Int) throws {
        let legacy = LegacyShortcutDefaults(
            triggerMode: "combo",
            doubleTapKey: nil,
            combo: .stored(#"{"carbonModifiers":\#(carbonModifiers),"carbonKeyCode":\#(keyCode)}"#)
        )

        let trigger = try #require(ShortcutSetting(legacy: legacy).trigger)

        #expect(trigger.route == .hotKey(carbonKeyCode: keyCode, carbonModifiers: carbonModifiers))
    }

    private static func key(_ code: Int) -> KeyCode {
        KeyCode(rawValue: UInt16(code))!
    }
}

private extension SingleKey {
    var asChord: ShortcutTrigger { .chord(chord) }
}
