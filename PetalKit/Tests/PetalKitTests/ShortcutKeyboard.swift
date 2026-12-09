import CoreGraphics
import Foundation
import IOKit.hidsystem
import Shared
@testable import ShortcutClient

struct ShortcutKeyboard {
    private(set) var modifiersDown: Set<ModifierKey> = []
    private(set) var keysDown: Set<KeyCode> = []

    var held: HeldModifiers { HeldModifiers(modifierKeysDown: modifiersDown) }

    func isDown(_ keyCode: UInt16) -> Bool {
        if let modifier = ModifierKey(keyCode: keyCode) { return modifiersDown.contains(modifier) }
        return KeyCode(rawValue: keyCode).map(keysDown.contains) ?? false
    }

    mutating func press(_ modifier: ModifierKey, at time: TimeInterval) -> InputEvent {
        modifiersDown.insert(modifier)
        return InputEvent(modifier: modifier, rawFlags: rawFlags(), time: time)
    }

    mutating func release(_ modifier: ModifierKey, at time: TimeInterval) -> InputEvent {
        modifiersDown.remove(modifier)
        return InputEvent(modifier: modifier, rawFlags: rawFlags(), time: time)
    }

    mutating func press(_ key: KeyCode, at time: TimeInterval) -> InputEvent {
        keysDown.insert(key)
        return InputEvent(kind: .keyDown(key, isRepeat: false), flags: HeldModifiers(rawFlags: rawFlags(for: key)), time: time)
    }

    func autoRepeat(_ key: KeyCode, at time: TimeInterval) -> InputEvent {
        InputEvent(kind: .keyDown(key, isRepeat: true), flags: HeldModifiers(rawFlags: rawFlags(for: key)), time: time)
    }

    mutating func release(_ key: KeyCode, at time: TimeInterval) -> InputEvent {
        keysDown.remove(key)
        return InputEvent(kind: .keyUp(key), flags: HeldModifiers(rawFlags: rawFlags(for: key)), time: time)
    }

    func posted(_ key: KeyCode, isDown: Bool, at time: TimeInterval) -> InputEvent {
        InputEvent(kind: isDown ? .keyDown(key, isRepeat: false) : .keyUp(key), flags: HeldModifiers(rawFlags: rawFlags(for: key)), time: time)
    }

    func mediaKey(isRepeat: Bool = false, at time: TimeInterval) -> InputEvent {
        InputEvent(kind: .mediaKeyDown(isRepeat: isRepeat), flags: HeldModifiers(rawFlags: rawFlags()), time: time)
    }

    func click(at time: TimeInterval) -> InputEvent {
        InputEvent(kind: .mouseDown, flags: HeldModifiers(rawFlags: rawFlags()), time: time)
    }

    private func rawFlags(for key: KeyCode? = nil) -> UInt64 {
        var flags = UInt64(NX_NONCOALSESCEDMASK)
        for modifier in modifiersDown {
            flags |= modifier.systemFlags
        }
        if key?.isFnFlagged == true {
            flags |= CGEventFlags.maskSecondaryFn.rawValue
        }
        return flags
    }
}

extension ModifierKey {
    var systemFlags: UInt64 {
        switch self {
        case .leftControl: UInt64(NX_DEVICELCTLKEYMASK) | CGEventFlags.maskControl.rawValue
        case .rightControl: UInt64(NX_DEVICERCTLKEYMASK) | CGEventFlags.maskControl.rawValue
        case .leftOption: UInt64(NX_DEVICELALTKEYMASK) | CGEventFlags.maskAlternate.rawValue
        case .rightOption: UInt64(NX_DEVICERALTKEYMASK) | CGEventFlags.maskAlternate.rawValue
        case .leftShift: UInt64(NX_DEVICELSHIFTKEYMASK) | CGEventFlags.maskShift.rawValue
        case .rightShift: UInt64(NX_DEVICERSHIFTKEYMASK) | CGEventFlags.maskShift.rawValue
        case .leftCommand: UInt64(NX_DEVICELCMDKEYMASK) | CGEventFlags.maskCommand.rawValue
        case .rightCommand: UInt64(NX_DEVICERCMDKEYMASK) | CGEventFlags.maskCommand.rawValue
        case .function: CGEventFlags.maskSecondaryFn.rawValue
        }
    }
}
