import AppKit
import Shared

extension InputEvent {
    init?(_ event: NSEvent) {
        guard event.cgEvent?.getIntegerValueField(.eventSourceUnixProcessID) != Int64(getpid()) else { return nil }
        let rawFlags = UInt64(event.modifierFlags.rawValue)
        switch event.type {
        case .keyDown:
            guard let key = KeyCode(rawValue: event.keyCode) else { return nil }
            self.init(kind: .keyDown(key, isRepeat: event.isARepeat), flags: HeldModifiers(rawFlags: rawFlags), time: event.timestamp)
        case .keyUp:
            guard let key = KeyCode(rawValue: event.keyCode) else { return nil }
            self.init(kind: .keyUp(key), flags: HeldModifiers(rawFlags: rawFlags), time: event.timestamp)
        case .flagsChanged:
            guard let modifier = ModifierKey(keyCode: event.keyCode) else { return nil }
            self.init(modifier: modifier, rawFlags: rawFlags, time: event.timestamp)
        case .systemDefined:
            guard let kind = Kind(mediaKey: event) else { return nil }
            self.init(kind: kind, flags: HeldModifiers(rawFlags: rawFlags), time: event.timestamp)
        default:
            return nil
        }
    }
}
