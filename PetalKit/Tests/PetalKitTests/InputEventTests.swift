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

        #expect(event == InputEvent(kind: expected, held: HeldModifiers(rawFlags: rawFlags), time: 3))
    }
}
