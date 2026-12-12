import AppKit
import Carbon.HIToolbox
import IOKit.hidsystem
import Shared

struct EventKeyboard {
    private(set) var modifiersDown: Set<ModifierKey> = []

    mutating func press(_ modifier: ModifierKey, at time: TimeInterval) -> NSEvent {
        modifiersDown.insert(modifier)
        return event(.flagsChanged, keyCode: modifier.keyCode, at: time)
    }

    mutating func release(_ modifier: ModifierKey, at time: TimeInterval) -> NSEvent {
        modifiersDown.remove(modifier)
        return event(.flagsChanged, keyCode: modifier.keyCode, at: time)
    }

    func keyDown(_ keyCode: Int, isRepeat: Bool = false, at time: TimeInterval) -> NSEvent {
        event(.keyDown, keyCode: keyCode, isRepeat: isRepeat, at: time)
    }

    func keyUp(_ keyCode: Int, at time: TimeInterval) -> NSEvent {
        event(.keyUp, keyCode: keyCode, at: time)
    }

    func mediaKey(isRepeat: Bool = false, at time: TimeInterval) -> NSEvent {
        Self.fromHardware(NSEvent.otherEvent(
            with: .systemDefined, location: .zero, modifierFlags: NSEvent.ModifierFlags(rawValue: UInt(flags)), timestamp: time,
            windowNumber: 0, context: nil, subtype: Int16(NX_SUBTYPE_AUX_CONTROL_BUTTONS),
            data1: Int(NX_KEYTYPE_SOUND_UP) << 16 | Int(NX_KEYDOWN) << 8 | (isRepeat ? 1 : 0), data2: -1
        )!)
    }

    func capsLock(at time: TimeInterval) -> NSEvent {
        Self.fromHardware(NSEvent.keyEvent(
            with: .flagsChanged, location: .zero, modifierFlags: .capsLock, timestamp: time, windowNumber: 0, context: nil,
            characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: UInt16(kVK_CapsLock)
        )!)
    }

    /// An event that this process builds carries this process's id as its source, as an event that it posts does.
    static func fromHardware(_ event: NSEvent) -> NSEvent {
        withSource(0, event)
    }

    static func postedByThisProcess(_ event: NSEvent) -> NSEvent {
        withSource(Int64(getpid()), event)
    }

    private static func withSource(_ processID: Int64, _ event: NSEvent) -> NSEvent {
        let cgEvent = event.cgEvent!
        cgEvent.setIntegerValueField(.eventSourceUnixProcessID, value: processID)
        return NSEvent(cgEvent: cgEvent)!
    }

    private var flags: UInt64 {
        modifiersDown.reduce(UInt64(0)) { $0 | $1.systemFlags }
    }

    private func event(_ type: NSEvent.EventType, keyCode: Int, isRepeat: Bool = false, at time: TimeInterval) -> NSEvent {
        var flags = flags
        if KeyCode(rawValue: UInt16(keyCode))?.isFnFlagged == true {
            flags |= ModifierKey.function.systemFlags
        }
        return Self.fromHardware(NSEvent.keyEvent(
            with: type, location: .zero, modifierFlags: NSEvent.ModifierFlags(rawValue: UInt(flags)), timestamp: time,
            windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: isRepeat, keyCode: UInt16(keyCode)
        )!)
    }
}

extension ModifierKey {
    var keyCode: Int {
        switch self {
        case .leftControl: kVK_Control
        case .rightControl: kVK_RightControl
        case .leftOption: kVK_Option
        case .rightOption: kVK_RightOption
        case .leftShift: kVK_Shift
        case .rightShift: kVK_RightShift
        case .leftCommand: kVK_Command
        case .rightCommand: kVK_RightCommand
        case .function: kVK_Function
        }
    }
}
