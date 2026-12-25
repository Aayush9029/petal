import Carbon.HIToolbox
@testable import Shared
import ShortcutClient
import Testing

struct ShortcutTriggerTests {
    @Test
    func `every key code from 0 to 127 is a key except the modifier keys and Caps Lock, which are 54 to 63`() {
        let codes = UInt16(0)...127
        let keys = codes.compactMap(KeyCode.init(rawValue:)).map(\.rawValue)
        let notKeys = codes.filter { KeyCode(rawValue: $0) == nil }

        #expect(notKeys == Array(54...63))
        #expect(keys == codes.filter { !notKeys.contains($0) })
    }

    @Test
    func `Fn is dropped from a chord on keys macOS flags with Fn and kept on others`() {
        for code in [
            kVK_F1, kVK_F12, kVK_F13, kVK_F20, kVK_UpArrow, kVK_LeftArrow, kVK_Home, kVK_End,
            kVK_PageUp, kVK_PageDown, kVK_ForwardDelete, kVK_Help, kVK_ANSI_KeypadClear,
        ] {
            let fnChord = KeyChord(modifiers: ModifierSet(option: .either, function: true), key: key(code))
            #expect(fnChord == KeyChord(modifiers: ModifierSet(option: .either), key: key(code)))
            #expect(!fnChord.modifiers.function)
        }
        let optionalF13: KeyCode? = key(kVK_F13)
        #expect(KeyChord(modifiers: ModifierSet(function: true), key: optionalF13) == KeyChord(modifiers: ModifierSet(), key: key(kVK_F13)))

        for code in [kVK_Space, kVK_ANSI_A, kVK_Return, kVK_Escape, kVK_ANSI_Keypad1] {
            #expect(KeyChord(modifiers: ModifierSet(function: true), key: key(code)).modifiers.function)
        }
    }

    @Test
    func `stored shortcut settings round-trip with sorted keys and default missing function flag to false`() {
        let canonical: [(String, ShortcutSetting, String)] = [
            (#"{"kind":"off"}"#, .off, #"{"kind":"off"}"#),
            (
                #"{"kind":"chord","modifiers":{"option":"either","function":false},"key":49}"#,
                .on(chord(ModifierSet(option: .either), kVK_Space)),
                #"{"key":49,"kind":"chord","modifiers":{"function":false,"option":"either"}}"#
            ),
            (
                #"{"kind":"chord","modifiers":{"function":true}}"#,
                .on(.chord(SingleKey.function.chord)),
                #"{"kind":"chord","modifiers":{"function":true}}"#
            ),
            (
                #"{"kind":"doubleTap","modifiers":{"command":"either","function":false}}"#,
                .on(.doubleTap(.modifier(.command, .either))),
                #"{"kind":"doubleTap","modifiers":{"command":"either","function":false}}"#
            ),
            (
                #"{"kind":"doubleTap","key":0}"#,
                .on(.doubleTap(.key(key(kVK_ANSI_A)))),
                #"{"key":0,"kind":"doubleTap"}"#
            ),
        ]
        for (stored, setting, encoded) in canonical {
            #expect(ShortcutSetting(rawValue: stored) == setting)
            #expect(setting.rawValue == encoded)
        }

        let roundTrip: [ShortcutSetting] = [
            .on(chord(ModifierSet(function: true), kVK_Space)),
            .on(chord(ModifierSet(control: .left, shift: .right), kVK_F13)),
            .on(chord(ModifierSet(control: .either, option: .left, shift: .right, command: .either), kVK_ANSI_D)),
            .on(chord(ModifierSet(), kVK_ANSI_Keypad5)),
            .on(.chord(SingleKey.modifier(.command, .right).chord)),
            .on(.chord(KeyChord(modifiers: ModifierSet(control: .either, option: .either), key: nil)!)),
            .on(.doubleTap(.modifier(.option, .left))),
            .on(.doubleTap(.function)),
            .on(.doubleTap(.key(key(kVK_F13)))),
        ]
        for setting in roundTrip {
            #expect(ShortcutSetting(rawValue: setting.rawValue) == setting)
        }

        let optionSpace = ShortcutSetting.on(chord(ModifierSet(option: .either), kVK_Space))
        #expect(ShortcutSetting(rawValue: #"{"kind":"chord","modifiers":{"option":"either"},"key":49}"#) == optionSpace)
    }

    @Test(arguments: [
        #"{"kind":"tripleTap","key":0}"#,
        #"{"key":49}"#,
        #"{"kind":"chord","modifiers":{"command":"either","function":false},"key":55}"#,
        #"{"kind":"chord","key":57}"#,
        #"{"kind":"doubleTap","key":63}"#,
        #"{"kind":"doubleTap","modifiers":{"command":"either","function":false},"key":0}"#,
        #"{"kind":"doubleTap","modifiers":{"command":"either","shift":"left","function":false}}"#,
        #"{"kind":"doubleTap","modifiers":{"command":"either","function":true}}"#,
        #"{"kind":"doubleTap","modifiers":{"function":false}}"#,
        #"{"kind":"doubleTap"}"#,
        #"{"kind":"chord","modifiers":{"function":false}}"#,
        #"{"kind":"chord"}"#,
        #"{"kind":"chord","modifiers":{"option":"middle"},"key":49}"#,
        #"{"kind":"chord","key":-1}"#,
        #"{"kind":"chord","key":65536}"#,
        #"{"kind":"off","key":49}"#,
        #"{"kind":"off","version":2}"#,
        #"{"kind":"chord","modifiers":{"option":"either","function":false},"button":3}"#,
        #"{"kind":"chord","modifiers":{"option":"either","capsLock":true,"function":false}}"#,
        #"{"kind":"chord","modifiers":{"function":true},"keys":[49,50]}"#,
        #"{"kind":"doubleTap","key":0,"count":3}"#,
        "option+space",
        "",
    ])
    func `a string that is not a valid setting reads as nil`(stored: String) {
        #expect(ShortcutSetting(rawValue: stored) == nil)
    }

    @Test
    func `dictation accepts chords with modifiers, lone modifiers, standalone keys, and double-taps, and refuses bare or Shift-only typing keys`() {
        let accepted: [ShortcutTrigger] = [
            chord(ModifierSet(option: .either), kVK_Space),
            chord(ModifierSet(option: .right), kVK_Space),
            chord(ModifierSet(function: true), kVK_ANSI_A),
            chord(ModifierSet(control: .either), kVK_Escape),
            chord(ModifierSet(function: true)),
            chord(ModifierSet(command: .right)),
            chord(ModifierSet(control: .either, option: .either)),
            chord(ModifierSet(), kVK_F1),
            chord(ModifierSet(), kVK_F13),
            chord(ModifierSet(shift: .either), kVK_F13),
            chord(ModifierSet(), kVK_ANSI_Keypad5),
            chord(ModifierSet(), kVK_ANSI_KeypadClear),
            chord(ModifierSet(), kVK_Home),
            chord(ModifierSet(), kVK_ForwardDelete),
            chord(ModifierSet(), kVK_Help),
            .doubleTap(.key(key(kVK_ANSI_A))),
            .doubleTap(.key(key(kVK_Space))),
            .doubleTap(.function),
            .doubleTap(.modifier(.command, .either)),
        ]
        for trigger in accepted {
            #expect(ShortcutAction.dictate.accepts(trigger), "\(trigger)")
            #expect(ShortcutAction.dictate.acceptedTrigger(in: .on(trigger)) == trigger)
        }

        let refused: [ShortcutTrigger] = [
            chord(ModifierSet(), kVK_ANSI_A),
            chord(ModifierSet(), kVK_ANSI_1),
            chord(ModifierSet(), kVK_Space),
            chord(ModifierSet(), kVK_Return),
            chord(ModifierSet(), kVK_Tab),
            chord(ModifierSet(), kVK_Delete),
            chord(ModifierSet(), kVK_Escape),
            chord(ModifierSet(), kVK_LeftArrow),
            chord(ModifierSet(shift: .either), kVK_ANSI_A),
            chord(ModifierSet(shift: .right), kVK_Space),
            chord(ModifierSet(shift: .either), kVK_LeftArrow),
        ]
        for trigger in refused {
            #expect(!ShortcutAction.dictate.accepts(trigger), "\(trigger)")
            #expect(ShortcutAction.dictate.acceptedTrigger(in: .on(trigger)) == nil)
        }
        #expect(ShortcutAction.dictate.acceptedTrigger(in: .off) == nil)
    }

    @Test
    func `either-side keyed chords and legacy combos route to hot keys, while sided modifiers, Fn, modifier-only chords, and double-taps use the event tap`() throws {
        let hotKeys: [(ModifierSet, Int, Int)] = [
            (ModifierSet(option: .either), kVK_Space, optionKey),
            (ModifierSet(option: .either, shift: .either), kVK_Space, optionKey | shiftKey),
            (ModifierSet(control: .either, option: .either, shift: .either, command: .either), kVK_ANSI_D, controlKey | optionKey | shiftKey | cmdKey),
            (ModifierSet(command: .either), kVK_F5, cmdKey),
            (ModifierSet(), kVK_F13, 0),
        ]
        for (modifiers, code, carbonModifiers) in hotKeys {
            #expect(chord(modifiers, code).route == .hotKey(carbonKeyCode: code, carbonModifiers: carbonModifiers))
        }

        let eventTapTriggers: [ShortcutTrigger] = [
            chord(ModifierSet(option: .right), kVK_Space),
            chord(ModifierSet(option: .either, command: .left), kVK_Space),
            chord(ModifierSet(function: true), kVK_Space),
            chord(ModifierSet(option: .either, function: true), kVK_ANSI_A),
            chord(ModifierSet(function: true)),
            chord(ModifierSet(command: .right)),
            chord(ModifierSet(control: .either, option: .either)),
            .doubleTap(.modifier(.option, .either)),
            .doubleTap(.function),
            .doubleTap(.key(key(kVK_ANSI_A))),
        ]
        for trigger in eventTapTriggers {
            #expect(trigger.route == .eventTap, "\(trigger)")
        }

        for (code, carbonModifiers) in [(kVK_Space, optionKey), (kVK_F5, cmdKey), (kVK_F13, 0), (kVK_UpArrow, controlKey | optionKey)] {
            let legacy = LegacyShortcutDefaults(
                triggerMode: "combo",
                doubleTapKey: nil,
                combo: .stored(#"{"carbonModifiers":\#(carbonModifiers),"carbonKeyCode":\#(code)}"#)
            )
            let trigger = try #require(ShortcutSetting(legacy: legacy).trigger)
            #expect(trigger.route == .hotKey(carbonKeyCode: code, carbonModifiers: carbonModifiers))
        }
    }
}

private func chord(_ modifiers: ModifierSet, _ keyCode: Int? = nil) -> ShortcutTrigger {
    .chord(KeyChord(modifiers: modifiers, key: keyCode.map(key))!)
}

private func key(_ code: Int) -> KeyCode {
    KeyCode(rawValue: UInt16(code))!
}
