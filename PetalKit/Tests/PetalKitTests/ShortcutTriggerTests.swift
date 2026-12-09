import Carbon.HIToolbox
@testable import Shared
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

    @Test(arguments: [
        (kVK_Control, ModifierKey.leftControl),
        (kVK_RightControl, .rightControl),
        (kVK_Option, .leftOption),
        (kVK_RightOption, .rightOption),
        (kVK_Shift, .leftShift),
        (kVK_RightShift, .rightShift),
        (kVK_Command, .leftCommand),
        (kVK_RightCommand, .rightCommand),
        (kVK_Function, .function),
    ])
    func `each modifier key code names its modifier key`(code: Int, modifier: ModifierKey) {
        #expect(ModifierKey(keyCode: UInt16(code)) == modifier)
    }

    @Test(arguments: [kVK_CapsLock, kVK_Space, kVK_ANSI_A])
    func `Caps Lock and ordinary keys are not modifier keys`(code: Int) {
        #expect(ModifierKey(keyCode: UInt16(code)) == nil)
    }

    @Test
    func `a chord needs a modifier or a key`() {
        let noKey: KeyCode? = nil
        let space: KeyCode? = key(kVK_Space)
        #expect(KeyChord(modifiers: ModifierSet(), key: noKey) == nil)
        #expect(KeyChord(modifiers: ModifierSet(), key: space)?.key == space)
        #expect(KeyChord(modifiers: ModifierSet(function: true), key: noKey)?.modifiers == ModifierSet(function: true))
        #expect(KeyChord(modifiers: ModifierSet(command: .right), key: noKey)?.modifiers == ModifierSet(command: .right))
    }

    @Test(arguments: [
        kVK_F1, kVK_F12, kVK_F13, kVK_F20, kVK_UpArrow, kVK_LeftArrow, kVK_Home, kVK_End,
        kVK_PageUp, kVK_PageDown, kVK_ForwardDelete, kVK_Help, kVK_ANSI_KeypadClear,
    ])
    func `Fn is dropped from a chord on a key macOS flags with Fn`(code: Int) {
        let fnChord = KeyChord(modifiers: ModifierSet(option: .either, function: true), key: key(code))
        #expect(fnChord == KeyChord(modifiers: ModifierSet(option: .either), key: key(code)))
        #expect(!fnChord.modifiers.function)
    }

    @Test
    func `Fn plus F13 is F13`() {
        let optionalF13: KeyCode? = key(kVK_F13)
        #expect(KeyChord(modifiers: ModifierSet(function: true), key: optionalF13) == KeyChord(modifiers: ModifierSet(), key: key(kVK_F13)))
    }

    @Test(arguments: [kVK_Space, kVK_ANSI_A, kVK_Return, kVK_Escape, kVK_ANSI_Keypad1])
    func `Fn stays in a chord on any other key`(code: Int) {
        #expect(KeyChord(modifiers: ModifierSet(function: true), key: key(code)).modifiers.function)
    }

    @Test(arguments: [
        (SingleKey.modifier(.control, .left), ModifierSet(control: .left), nil),
        (.modifier(.option, .either), ModifierSet(option: .either), nil),
        (.modifier(.shift, .right), ModifierSet(shift: .right), nil),
        (.modifier(.command, .right), ModifierSet(command: .right), nil),
        (.function, ModifierSet(function: true), nil),
        (.key(key(kVK_ANSI_A)), ModifierSet(), key(kVK_ANSI_A)),
        (.key(key(kVK_F13)), ModifierSet(), key(kVK_F13)),
    ] as [(SingleKey, ModifierSet, KeyCode?)])
    func `a single key's chord holds that key and nothing else`(single: SingleKey, modifiers: ModifierSet, key: KeyCode?) {
        #expect(single.chord.modifiers == modifiers)
        #expect(single.chord.key == key)
    }

    @Test(arguments: [
        (#"{"kind":"off"}"#, ShortcutSetting.off, #"{"kind":"off"}"#),
        (
            #"{"kind":"chord","modifiers":{"option":"either","function":false},"key":49}"#,
            .on(.chord(KeyChord(modifiers: ModifierSet(option: .either), key: key(kVK_Space)))),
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
    ])
    func `each stored form in the design decodes and encodes with sorted keys`(stored: String, setting: ShortcutSetting, encoded: String) {
        #expect(ShortcutSetting(rawValue: stored) == setting)
        #expect(setting.rawValue == encoded)
    }

    @Test(arguments: [
        ShortcutSetting.off,
        .on(.chord(KeyChord(modifiers: ModifierSet(option: .either), key: key(kVK_Space)))),
        .on(.chord(KeyChord(modifiers: ModifierSet(function: true), key: key(kVK_Space)))),
        .on(.chord(KeyChord(modifiers: ModifierSet(control: .left, shift: .right), key: key(kVK_F13)))),
        .on(.chord(KeyChord(modifiers: ModifierSet(control: .either, option: .left, shift: .right, command: .either), key: key(kVK_ANSI_D)))),
        .on(.chord(KeyChord(modifiers: ModifierSet(), key: key(kVK_ANSI_Keypad5)))),
        .on(.chord(SingleKey.modifier(.command, .right).chord)),
        .on(.chord(KeyChord(modifiers: ModifierSet(control: .either, option: .either), key: nil)!)),
        .on(.doubleTap(.modifier(.option, .left))),
        .on(.doubleTap(.function)),
        .on(.doubleTap(.key(key(kVK_F13)))),
    ])
    func `every setting reads back from its stored string`(setting: ShortcutSetting) {
        #expect(ShortcutSetting(rawValue: setting.rawValue) == setting)
    }

    @Test
    func `a stored chord without a function flag means Fn is up`() {
        let optionSpace = ShortcutSetting.on(.chord(KeyChord(modifiers: ModifierSet(option: .either), key: key(kVK_Space))))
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
}

private func key(_ code: Int) -> KeyCode {
    KeyCode(rawValue: UInt16(code))!
}
