import Foundation
import Shared

struct InputEvent: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case keyDown(KeyCode, isRepeat: Bool)
        case keyUp(KeyCode)
        case modifierDown(ModifierKey)
        case modifierUp(ModifierKey)
        case mouseDown
    }

    var kind: Kind
    var held: HeldModifiers
    var time: TimeInterval
}

extension InputEvent {
    init(modifier: ModifierKey, rawFlags: UInt64, time: TimeInterval) {
        let held = HeldModifiers(rawFlags: rawFlags)
        self.init(kind: held.isDown(modifier) ? .modifierDown(modifier) : .modifierUp(modifier), held: held, time: time)
    }
}

struct HeldModifiers: Equatable, Sendable {
    struct Sides: OptionSet, Hashable, Sendable {
        let rawValue: UInt8

        static let left = Sides(rawValue: 1 << 0)
        static let right = Sides(rawValue: 1 << 1)
        /// The group is down on a side the flags do not name, as in an event that another app posted.
        static let unsided = Sides(rawValue: 1 << 2)
    }

    var control: Sides = []
    var option: Sides = []
    var shift: Sides = []
    var command: Sides = []
    var function = false
}

extension HeldModifiers {
    init(rawFlags: UInt64) {
        control = Sides(rawFlags, left: 0x1, right: 0x2000, group: 0x4_0000)
        option = Sides(rawFlags, left: 0x20, right: 0x40, group: 0x8_0000)
        shift = Sides(rawFlags, left: 0x2, right: 0x4, group: 0x2_0000)
        command = Sides(rawFlags, left: 0x8, right: 0x10, group: 0x10_0000)
        function = rawFlags & 0x80_0000 != 0
    }

    init(modifierKeysDown: Set<ModifierKey>) {
        for key in modifierKeysDown {
            if let (group, side) = key.groupAndSide {
                self[keyPath: group].insert(side)
            } else {
                function = true
            }
        }
    }

    func isDown(_ key: ModifierKey) -> Bool {
        guard let (group, side) = key.groupAndSide else { return function }
        return !self[keyPath: group].isDisjoint(with: [side, .unsided])
    }

    func matches(_ required: ModifierSet) -> Bool {
        function == required.function && groups(required).allSatisfy { required, sides in
            switch required {
            case nil: sides.isEmpty
            case .either: !sides.isEmpty
            case .left: sides.contains(.left) && !sides.contains(.right)
            case .right: sides.contains(.right) && !sides.contains(.left)
            }
        }
    }

    func stillHolds(_ required: ModifierSet) -> Bool {
        (function || !required.function) && groups(required).allSatisfy { required, sides in
            switch required {
            case nil: true
            case .either: !sides.isEmpty
            case .left: sides.contains(.left)
            case .right: sides.contains(.right)
            }
        }
    }

    private func groups(_ required: ModifierSet) -> [(ModifierSide?, Sides)] {
        [(required.control, control), (required.option, option), (required.shift, shift), (required.command, command)]
    }
}

private extension HeldModifiers.Sides {
    init(_ rawFlags: UInt64, left: UInt64, right: UInt64, group: UInt64) {
        self = []
        if rawFlags & left != 0 { insert(.left) }
        if rawFlags & right != 0 { insert(.right) }
        if isEmpty, rawFlags & group != 0 { insert(.unsided) }
    }
}

private extension ModifierKey {
    var groupAndSide: (WritableKeyPath<HeldModifiers, HeldModifiers.Sides>, HeldModifiers.Sides)? {
        switch self {
        case .leftControl: (\.control, .left)
        case .rightControl: (\.control, .right)
        case .leftOption: (\.option, .left)
        case .rightOption: (\.option, .right)
        case .leftShift: (\.shift, .left)
        case .rightShift: (\.shift, .right)
        case .leftCommand: (\.command, .left)
        case .rightCommand: (\.command, .right)
        case .function: nil
        }
    }
}
