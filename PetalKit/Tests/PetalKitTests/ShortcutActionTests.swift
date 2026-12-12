import Carbon.HIToolbox
import Shared
import Testing

struct ShortcutActionTests {
    @Test(arguments: [
        chord(ModifierSet(option: .either), kVK_Space),
        chord(ModifierSet(option: .either, shift: .either), kVK_Space),
        chord(ModifierSet(option: .right), kVK_Space),
        chord(ModifierSet(function: true), kVK_ANSI_A),
        chord(ModifierSet(command: .either), kVK_ANSI_C),
        chord(ModifierSet(control: .either), kVK_LeftArrow),
        chord(ModifierSet(control: .either), kVK_Escape),
        chord(ModifierSet(function: true)),
        chord(ModifierSet(command: .right)),
        chord(ModifierSet(shift: .left)),
        chord(ModifierSet(control: .either, option: .either)),
        chord(ModifierSet(), kVK_F1),
        chord(ModifierSet(), kVK_F13),
        chord(ModifierSet(), kVK_F20),
        chord(ModifierSet(shift: .either), kVK_F13),
        chord(ModifierSet(), kVK_ANSI_Keypad5),
        chord(ModifierSet(), kVK_ANSI_KeypadEnter),
        chord(ModifierSet(), kVK_ANSI_KeypadClear),
        chord(ModifierSet(), kVK_Home),
        chord(ModifierSet(), kVK_End),
        chord(ModifierSet(), kVK_PageUp),
        chord(ModifierSet(), kVK_PageDown),
        chord(ModifierSet(), kVK_ForwardDelete),
        chord(ModifierSet(), kVK_Help),
        .doubleTap(.key(key(kVK_ANSI_A))),
        .doubleTap(.key(key(kVK_Space))),
        .doubleTap(.key(key(kVK_F13))),
        .doubleTap(.function),
        .doubleTap(.modifier(.command, .either)),
        .doubleTap(.modifier(.shift, .right)),
    ])
    func `dictation accepts a chord with a modifier, a lone modifier, a key that may stand alone and every double-tap`(trigger: ShortcutTrigger) {
        #expect(ShortcutAction.dictate.accepts(trigger))
        #expect(ShortcutAction.dictate.acceptedTrigger(in: .on(trigger)) == trigger)
    }

    @Test(arguments: [
        chord(ModifierSet(), kVK_ANSI_A),
        chord(ModifierSet(), kVK_ANSI_1),
        chord(ModifierSet(), kVK_ANSI_Period),
        chord(ModifierSet(), kVK_Space),
        chord(ModifierSet(), kVK_Return),
        chord(ModifierSet(), kVK_Tab),
        chord(ModifierSet(), kVK_Delete),
        chord(ModifierSet(), kVK_Escape),
        chord(ModifierSet(), kVK_LeftArrow),
        chord(ModifierSet(), kVK_UpArrow),
        chord(ModifierSet(shift: .either), kVK_ANSI_A),
        chord(ModifierSet(shift: .right), kVK_Space),
        chord(ModifierSet(shift: .either), kVK_LeftArrow),
    ])
    func `dictation refuses one press of a typing or editing key, alone or with Shift`(trigger: ShortcutTrigger) {
        #expect(!ShortcutAction.dictate.accepts(trigger))
        #expect(ShortcutAction.dictate.acceptedTrigger(in: .on(trigger)) == nil)
    }

    @Test
    func `an action has no trigger while its setting is off`() {
        #expect(ShortcutAction.dictate.acceptedTrigger(in: .off) == nil)
    }

    @Test
    func `of every key code, only the function keys, the keypad keys and six navigation keys can be pressed alone`() {
        let alone = (UInt16.min...UInt16.max).compactMap(KeyCode.init(rawValue:)).filter {
            ShortcutAction.dictate.accepts(.chord(KeyChord(modifiers: ModifierSet(), key: $0)))
        }

        #expect(Set(alone.map { Int($0.rawValue) }) == keysThatStandAlone)
    }
}

private let keysThatStandAlone: Set<Int> = [
    kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10,
    kVK_F11, kVK_F12, kVK_F13, kVK_F14, kVK_F15, kVK_F16, kVK_F17, kVK_F18, kVK_F19, kVK_F20,
    kVK_ANSI_Keypad0, kVK_ANSI_Keypad1, kVK_ANSI_Keypad2, kVK_ANSI_Keypad3, kVK_ANSI_Keypad4,
    kVK_ANSI_Keypad5, kVK_ANSI_Keypad6, kVK_ANSI_Keypad7, kVK_ANSI_Keypad8, kVK_ANSI_Keypad9,
    kVK_ANSI_KeypadDecimal, kVK_ANSI_KeypadMultiply, kVK_ANSI_KeypadPlus, kVK_ANSI_KeypadClear,
    kVK_ANSI_KeypadDivide, kVK_ANSI_KeypadEnter, kVK_ANSI_KeypadMinus, kVK_ANSI_KeypadEquals, kVK_JIS_KeypadComma,
    kVK_Home, kVK_End, kVK_PageUp, kVK_PageDown, kVK_ForwardDelete, kVK_Help,
]

private func chord(_ modifiers: ModifierSet, _ keyCode: Int? = nil) -> ShortcutTrigger {
    .chord(KeyChord(modifiers: modifiers, key: keyCode.map(key))!)
}

private func key(_ code: Int) -> KeyCode {
    KeyCode(rawValue: UInt16(code))!
}
