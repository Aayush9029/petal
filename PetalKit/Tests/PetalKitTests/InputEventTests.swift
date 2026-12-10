import CoreGraphics
import IOKit.hidsystem
import Shared
@testable import ShortcutClient
import Testing

struct InputEventTests {
    @Test(arguments: [
        (ModifierKey.leftControl, HeldModifiers(control: .left)),
        (.rightControl, HeldModifiers(control: .right)),
        (.leftOption, HeldModifiers(option: .left)),
        (.rightOption, HeldModifiers(option: .right)),
        (.leftShift, HeldModifiers(shift: .left)),
        (.rightShift, HeldModifiers(shift: .right)),
        (.leftCommand, HeldModifiers(command: .left)),
        (.rightCommand, HeldModifiers(command: .right)),
        (.function, HeldModifiers(function: true)),
    ])
    func `the flags of one modifier key read as that key alone`(key: ModifierKey, expected: HeldModifiers) {
        #expect(HeldModifiers(rawFlags: key.systemFlags) == expected)
        #expect(HeldModifiers(modifierKeysDown: [key]) == expected)
        #expect(ModifierKey.allCases.filter(expected.isDown) == [key])
    }

    @Test
    func `the flags of several modifier keys read as all of them`() {
        let keys: Set<ModifierKey> = [.leftControl, .leftOption, .rightOption, .rightShift, .function]
        let expected = HeldModifiers(control: .left, option: [.left, .right], shift: .right, function: true)

        #expect(HeldModifiers(rawFlags: keys.reduce(0) { $0 | $1.systemFlags }) == expected)
        #expect(HeldModifiers(modifierKeysDown: keys) == expected)
    }

    @Test(arguments: [
        (CGEventFlags.maskControl, HeldModifiers(control: .unsided)),
        (.maskAlternate, HeldModifiers(option: .unsided)),
        (.maskShift, HeldModifiers(shift: .unsided)),
        (.maskCommand, HeldModifiers(command: .unsided)),
    ])
    func `a group flag with no side bit reads as held on no known side`(flag: CGEventFlags, expected: HeldModifiers) {
        #expect(HeldModifiers(rawFlags: flag.rawValue) == expected)
    }

    @Test
    func `flags that are not modifier keys read as nothing held`() {
        let noise: CGEventFlags = [.maskAlphaShift, .maskNumericPad, .maskHelp, .maskNonCoalesced]

        #expect(HeldModifiers(rawFlags: noise.rawValue) == HeldModifiers())
        #expect(HeldModifiers(rawFlags: 0) == HeldModifiers())
    }

    @Test(arguments: [
        (nil, [], true, true),
        (nil, .left, false, true),
        (nil, .unsided, false, true),
        (.either, [], false, false),
        (.either, .left, true, true),
        (.either, .right, true, true),
        (.either, [.left, .right], true, true),
        (.either, .unsided, true, true),
        (.left, [], false, false),
        (.left, .left, true, true),
        (.left, .right, false, false),
        (.left, [.left, .right], false, true),
        (.left, .unsided, false, false),
        (.right, [], false, false),
        (.right, .right, true, true),
        (.right, .left, false, false),
        (.right, [.left, .right], false, true),
        (.right, .unsided, false, false),
    ] as [(ModifierSide?, HeldModifiers.Sides, Bool, Bool)])
    func `a required side matches that side alone and stays held while that side is down`(
        required: ModifierSide?,
        down: HeldModifiers.Sides,
        matches: Bool,
        stillHolds: Bool
    ) {
        for group in [\ModifierSet.control, \.option, \.shift, \.command] {
            var modifiers = ModifierSet()
            modifiers[keyPath: group] = required
            let held = HeldModifiers(group, down)

            #expect(held.matches(modifiers) == matches)
            #expect(held.stillHolds(modifiers) == stillHolds)
        }
    }

    @Test(arguments: [
        (false, false, true, true),
        (false, true, false, true),
        (true, false, false, false),
        (true, true, true, true),
    ])
    func `Fn matches when it is as required and stays held while it is down`(required: Bool, isDown: Bool, matches: Bool, stillHolds: Bool) {
        let held = HeldModifiers(option: .left, function: isDown)
        let modifiers = ModifierSet(option: .either, function: required)

        #expect(held.matches(modifiers) == matches)
        #expect(held.stillHolds(modifiers) == stillHolds)
    }

    @Test(arguments: [
        (ModifierKey.rightOption, ModifierKey.rightOption.systemFlags, InputEvent.Kind.modifierDown(.rightOption)),
        (.rightOption, 0, .modifierUp(.rightOption)),
        (.rightOption, ModifierKey.leftOption.systemFlags, .modifierUp(.rightOption)),
        (.leftOption, ModifierKey.leftOption.systemFlags | ModifierKey.rightOption.systemFlags, .modifierDown(.leftOption)),
        (.leftOption, CGEventFlags.maskAlternate.rawValue, .modifierDown(.leftOption)),
        (.function, ModifierKey.function.systemFlags | ModifierKey.leftShift.systemFlags, .modifierDown(.function)),
        (.function, ModifierKey.leftShift.systemFlags, .modifierUp(.function)),
    ])
    func `a modifier event is a press when its flags show the key down`(key: ModifierKey, rawFlags: UInt64, expected: InputEvent.Kind) {
        let event = InputEvent(modifier: key, rawFlags: rawFlags, time: 3)

        #expect(event == InputEvent(kind: expected, flags: HeldModifiers(rawFlags: rawFlags), time: 3))
    }
}

private extension HeldModifiers {
    init(_ group: WritableKeyPath<ModifierSet, ModifierSide?>, _ sides: Sides) {
        self.init()
        switch group {
        case \.control: control = sides
        case \.option: option = sides
        case \.shift: shift = sides
        default: command = sides
        }
    }
}
