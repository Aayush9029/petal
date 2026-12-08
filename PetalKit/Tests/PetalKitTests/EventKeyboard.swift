import AppKit
import Carbon.HIToolbox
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

    private func event(_ type: NSEvent.EventType, keyCode: Int, isRepeat: Bool = false, at time: TimeInterval) -> NSEvent {
        var flags = modifiersDown.reduce(UInt64(0)) { $0 | $1.systemFlags }
        if KeyCode(rawValue: UInt16(keyCode))?.isFnFlagged == true {
            flags |= ModifierKey.function.systemFlags
        }
        return NSEvent.keyEvent(
            with: type, location: .zero, modifierFlags: NSEvent.ModifierFlags(rawValue: UInt(flags)), timestamp: time,
            windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: isRepeat, keyCode: UInt16(keyCode)
        )!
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
