import AppKit
import CoreGraphics
import Foundation
import IOKit.hidsystem
import Shared

struct InputEvent: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case keyDown(KeyCode, isRepeat: Bool)
        case keyUp(KeyCode)
        case mediaKeyDown(isRepeat: Bool)
        case modifierDown(ModifierKey)
        case modifierUp(ModifierKey)
        case mouseDown
    }

    var kind: Kind
    var flags: HeldModifiers
    var time: TimeInterval
}

extension InputEvent {
    init(modifier: ModifierKey, rawFlags: UInt64, time: TimeInterval) {
        let flags = HeldModifiers(rawFlags: rawFlags)
        self.init(kind: flags.isDown(modifier) ? .modifierDown(modifier) : .modifierUp(modifier), flags: flags, time: time)
    }
}

extension InputEvent {
    /// The time now on the clock of `time`. An event's timestamp counts nanoseconds on the uptime clock.
    static var now: TimeInterval {
        TimeInterval(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / TimeInterval(NSEC_PER_SEC)
    }

    init?(type: CGEventType, event: CGEvent) {
        guard event.getIntegerValueField(.eventSourceUnixProcessID) != Int64(getpid()) else { return nil }
        let rawFlags = event.flags.rawValue
        let flags = HeldModifiers(rawFlags: rawFlags)
        let time = TimeInterval(event.timestamp) / TimeInterval(NSEC_PER_SEC)
        let keyCode = UInt16(exactly: event.getIntegerValueField(.keyboardEventKeycode))
        switch type {
        case .flagsChanged:
            guard let modifier = keyCode.flatMap(ModifierKey.init(keyCode:)) else { return nil }
            self.init(modifier: modifier, rawFlags: rawFlags, time: time)
        case .keyDown:
            guard let key = keyCode.flatMap(KeyCode.init(rawValue:)) else { return nil }
            let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
            self.init(kind: .keyDown(key, isRepeat: isRepeat), flags: flags, time: time)
        case .keyUp:
            guard let key = keyCode.flatMap(KeyCode.init(rawValue:)) else { return nil }
            self.init(kind: .keyUp(key), flags: flags, time: time)
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            self.init(kind: .mouseDown, flags: flags, time: time)
        case .scrollWheel:
            guard event.getIntegerValueField(.scrollWheelEventMomentumPhase) == 0, event.scrolls else { return nil }
            self.init(kind: .mouseDown, flags: flags, time: time)
        case .systemDefined:
            guard let systemEvent = NSEvent(cgEvent: event), let kind = Kind(mediaKey: systemEvent) else { return nil }
            self.init(kind: kind, flags: flags, time: time)
        default:
            return nil
        }
    }
}

extension InputEvent {
    /// Reads a keyboard event that AppKit delivers.
    init?(_ event: NSEvent) {
        guard let event = event.cgEvent, let input = InputEvent(type: event.type, event: event), input.kind != .mouseDown else { return nil }
        self = input
    }

    /// The modifiers held as `key` goes down. macOS flags Fn on some keys whether or not Fn is held, so Fn comes from the tracked state.
    func modifiers(pressing key: KeyCode, tracked: HeldModifiers) -> HeldModifiers {
        var modifiers = flags
        modifiers.function = tracked.function && !key.isFnFlagged
        return modifiers
    }
}

private extension CGEvent {
    // A trackpad also sends scroll events that move nothing, when fingers touch it and when they lift.
    var scrolls: Bool {
        getIntegerValueField(.scrollWheelEventPointDeltaAxis1) != 0 || getIntegerValueField(.scrollWheelEventPointDeltaAxis2) != 0
    }
}

extension InputEvent.Kind {
    init?(mediaKey event: NSEvent) {
        guard event.type == .systemDefined, event.subtype.rawValue == NX_SUBTYPE_AUX_CONTROL_BUTTONS else { return nil }
        // The data of such an event holds NX_KEYDOWN or NX_KEYUP in bits 8 to 15, and bit 0 is set for a repeat.
        let data = event.data1
        guard (data >> 8) & 0xFF == NX_KEYDOWN else { return nil }
        self = .mediaKeyDown(isRepeat: data & 1 != 0)
    }
}

extension CGEventType {
    static let systemDefined = CGEventType(rawValue: UInt32(NX_SYSDEFINED))!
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
        control = Sides(rawFlags, left: NX_DEVICELCTLKEYMASK, right: NX_DEVICERCTLKEYMASK, group: .maskControl)
        option = Sides(rawFlags, left: NX_DEVICELALTKEYMASK, right: NX_DEVICERALTKEYMASK, group: .maskAlternate)
        shift = Sides(rawFlags, left: NX_DEVICELSHIFTKEYMASK, right: NX_DEVICERSHIFTKEYMASK, group: .maskShift)
        command = Sides(rawFlags, left: NX_DEVICELCMDKEYMASK, right: NX_DEVICERCMDKEYMASK, group: .maskCommand)
        function = CGEventFlags(rawValue: rawFlags).contains(.maskSecondaryFn)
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
    init(_ rawFlags: UInt64, left: Int32, right: Int32, group: CGEventFlags) {
        self = []
        if rawFlags & UInt64(left) != 0 { insert(.left) }
        if rawFlags & UInt64(right) != 0 { insert(.right) }
        if isEmpty, rawFlags & group.rawValue != 0 { insert(.unsided) }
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
