import Carbon.HIToolbox
import KeyboardShortcuts
import Shared

public extension ShortcutTrigger {
    func keyCaps(layoutName: (KeyCode) -> String?) -> [String] {
        switch self {
        case let .chord(chord):
            return chord.keyCaps(layoutName: layoutName)
        case let .doubleTap(key):
            let caps = key.chord.keyCaps(layoutName: layoutName)
            return caps + caps
        }
    }

    @MainActor
    var keyCaps: [String] {
        keyCaps { KeyboardShortcuts.Shortcut(carbonKeyCode: Int($0.rawValue)).keyToCharacter() }
    }
}

private extension KeyChord {
    func keyCaps(layoutName: (KeyCode) -> String?) -> [String] {
        let groups = [("⌃", modifiers.control), ("⌥", modifiers.option), ("⇧", modifiers.shift), ("⌘", modifiers.command)]
        let sided = groups.compactMap { symbol, side -> String? in
            switch side {
            case nil: nil
            case .either: symbol
            case .left: "Left \(symbol)"
            case .right: "Right \(symbol)"
            }
        }
        return sided + (modifiers.function ? ["fn"] : []) + (key.map { [$0.name(layoutName: layoutName)] } ?? [])
    }
}

private extension KeyCode {
    func name(layoutName: (KeyCode) -> String?) -> String {
        if let name = Self.names[Int(rawValue)] { return name }
        let visible = String(String.UnicodeScalarView((layoutName(self) ?? "").unicodeScalars.filter(\.isVisible)))
        guard !visible.isEmpty else { return "Key \(rawValue)" }
        let upper = visible.uppercased()
        return upper.count == visible.count ? upper : visible
    }

    static let names: [Int: String] = [
        kVK_Space: "Space", kVK_Return: "Return", kVK_Tab: "Tab", kVK_Delete: "Delete", kVK_Escape: "Esc",
        kVK_ForwardDelete: "Forward Delete", kVK_Help: "Help",
        kVK_Home: "Home", kVK_End: "End", kVK_PageUp: "Page Up", kVK_PageDown: "Page Down",
        kVK_LeftArrow: "←", kVK_RightArrow: "→", kVK_UpArrow: "↑", kVK_DownArrow: "↓",
        kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4", kVK_F5: "F5", kVK_F6: "F6", kVK_F7: "F7",
        kVK_F8: "F8", kVK_F9: "F9", kVK_F10: "F10", kVK_F11: "F11", kVK_F12: "F12", kVK_F13: "F13", kVK_F14: "F14",
        kVK_F15: "F15", kVK_F16: "F16", kVK_F17: "F17", kVK_F18: "F18", kVK_F19: "F19", kVK_F20: "F20",
        kVK_ANSI_Keypad0: "Keypad 0", kVK_ANSI_Keypad1: "Keypad 1", kVK_ANSI_Keypad2: "Keypad 2",
        kVK_ANSI_Keypad3: "Keypad 3", kVK_ANSI_Keypad4: "Keypad 4", kVK_ANSI_Keypad5: "Keypad 5",
        kVK_ANSI_Keypad6: "Keypad 6", kVK_ANSI_Keypad7: "Keypad 7", kVK_ANSI_Keypad8: "Keypad 8",
        kVK_ANSI_Keypad9: "Keypad 9", kVK_ANSI_KeypadDecimal: "Keypad .", kVK_ANSI_KeypadMultiply: "Keypad *",
        kVK_ANSI_KeypadPlus: "Keypad +", kVK_ANSI_KeypadMinus: "Keypad -", kVK_ANSI_KeypadDivide: "Keypad /",
        kVK_ANSI_KeypadEquals: "Keypad =", kVK_ANSI_KeypadEnter: "Keypad Enter", kVK_ANSI_KeypadClear: "Keypad Clear",
        kVK_JIS_KeypadComma: "Keypad ,",
        kVK_VolumeUp: "Volume Up", kVK_VolumeDown: "Volume Down", kVK_Mute: "Mute",
        kVK_JIS_Eisu: "英数", kVK_JIS_Kana: "かな", kVK_ContextualMenu: "Menu",
    ]
}

private extension Unicode.Scalar {
    var isVisible: Bool {
        switch properties.generalCategory {
        case .control, .format, .spaceSeparator, .lineSeparator, .paragraphSeparator, .privateUse, .surrogate, .unassigned: false
        default: true
        }
    }
}
