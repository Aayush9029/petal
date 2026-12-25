import CoreGraphics
import IOKit.hidsystem
import Shared
@testable import ShortcutClient
import Testing

struct InputEventTests {
    @Test
    func `HeldModifiers parses sided, unsided, combined, and non-modifier flags`() {
        let singleCases: [(ModifierKey, HeldModifiers)] = [
            (.leftControl, HeldModifiers(control: .left)),
            (.rightControl, HeldModifiers(control: .right)),
            (.leftOption, HeldModifiers(option: .left)),
            (.rightOption, HeldModifiers(option: .right)),
            (.leftShift, HeldModifiers(shift: .left)),
            (.rightShift, HeldModifiers(shift: .right)),
            (.leftCommand, HeldModifiers(command: .left)),
            (.rightCommand, HeldModifiers(command: .right)),
            (.function, HeldModifiers(function: true)),
        ]
        for (key, expected) in singleCases {
            #expect(HeldModifiers(rawFlags: key.systemFlags) == expected)
            #expect(HeldModifiers(modifierKeysDown: [key]) == expected)
            #expect(ModifierKey.allCases.filter(expected.isDown) == [key])
        }

        let keys: Set<ModifierKey> = [.leftControl, .leftOption, .rightOption, .rightShift, .function]
        let combined = HeldModifiers(control: .left, option: [.left, .right], shift: .right, function: true)
        #expect(HeldModifiers(rawFlags: keys.reduce(0) { $0 | $1.systemFlags }) == combined)
        #expect(HeldModifiers(modifierKeysDown: keys) == combined)

        let unsidedCases: [(CGEventFlags, HeldModifiers)] = [
            (.maskControl, HeldModifiers(control: .unsided)),
            (.maskAlternate, HeldModifiers(option: .unsided)),
            (.maskShift, HeldModifiers(shift: .unsided)),
            (.maskCommand, HeldModifiers(command: .unsided)),
        ]
        for (flag, expected) in unsidedCases {
            #expect(HeldModifiers(rawFlags: flag.rawValue) == expected)
        }

        let noise: CGEventFlags = [.maskAlphaShift, .maskNumericPad, .maskHelp, .maskNonCoalesced]
        #expect(HeldModifiers(rawFlags: noise.rawValue) == HeldModifiers())
        #expect(HeldModifiers(rawFlags: 0) == HeldModifiers())
    }

    @Test
    func `HeldModifiers matches and holds required modifier sides and Fn`() {
        let sideCases: [(ModifierSide?, HeldModifiers.Sides, Bool, Bool)] = [
            (nil, [], true, true),
            (nil, .left, false, true),
            (nil, .unsided, false, true),
            (.either, [], false, false),
            (.either, .left, true, true),
            (.either, [.left, .right], true, true),
            (.either, .unsided, true, true),
            (.left, [], false, false),
            (.left, .left, true, true),
            (.left, .right, false, false),
            (.left, [.left, .right], false, true),
            (.left, .unsided, false, false),
            (.right, .right, true, true),
            (.right, .left, false, false),
            (.right, [.left, .right], false, true),
            (.right, .unsided, false, false),
        ]
        for (required, down, matches, stillHolds) in sideCases {
            for group in [\ModifierSet.control, \.option, \.shift, \.command] {
                var modifiers = ModifierSet()
                modifiers[keyPath: group] = required
                let held = HeldModifiers(group, down)
                #expect(held.matches(modifiers) == matches)
                #expect(held.stillHolds(modifiers) == stillHolds)
            }
        }

        for (required, isDown, matches, stillHolds) in [
            (false, false, true, true),
            (false, true, false, true),
            (true, false, false, false),
            (true, true, true, true),
        ] {
            let held = HeldModifiers(option: .left, function: isDown)
            let modifiers = ModifierSet(option: .either, function: required)
            #expect(held.matches(modifiers) == matches)
            #expect(held.stillHolds(modifiers) == stillHolds)
        }
    }

    @Test
    func `modifier events distinguish press from release and key state reads codes up to 255`() {
        let cases: [(ModifierKey, UInt64, InputEvent.Kind)] = [
            (.rightOption, ModifierKey.rightOption.systemFlags, .modifierDown(.rightOption)),
            (.rightOption, 0, .modifierUp(.rightOption)),
            (.rightOption, ModifierKey.leftOption.systemFlags, .modifierUp(.rightOption)),
            (.leftOption, ModifierKey.leftOption.systemFlags | ModifierKey.rightOption.systemFlags, .modifierDown(.leftOption)),
            (.leftOption, CGEventFlags.maskAlternate.rawValue, .modifierDown(.leftOption)),
            (.function, ModifierKey.function.systemFlags | ModifierKey.leftShift.systemFlags, .modifierDown(.function)),
            (.function, ModifierKey.leftShift.systemFlags, .modifierUp(.function)),
        ]
        for (key, rawFlags, expected) in cases {
            let event = InputEvent(modifier: key, rawFlags: rawFlags, time: 3)
            #expect(event == InputEvent(kind: expected, flags: HeldModifiers(rawFlags: rawFlags), time: 3))
        }

        for code in [0, 49, 127, 128, 200, 255] as [CGKeyCode] {
            #expect(KeyCode.down { $0 == code } == [KeyCode(rawValue: code)!])
        }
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
