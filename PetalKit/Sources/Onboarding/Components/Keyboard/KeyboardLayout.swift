import Carbon.HIToolbox

/// The compact ANSI layout of a Mac keyboard. Each row is 14.5 key units wide.
enum KeyboardLayout {
    static let functionRow: [KeyboardKey] = [key("esc", kVK_Escape, units: 1.5)]
        + zip(1..., [kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10, kVK_F11, kVK_F12])
        .map { key("F\($0)", $1) }
        + [KeyboardKey(label: "", role: .inert)]

    static let rows: [[KeyboardKey]] = [
        [
            key("`", kVK_ANSI_Grave), key("1", kVK_ANSI_1), key("2", kVK_ANSI_2), key("3", kVK_ANSI_3), key("4", kVK_ANSI_4),
            key("5", kVK_ANSI_5), key("6", kVK_ANSI_6), key("7", kVK_ANSI_7), key("8", kVK_ANSI_8), key("9", kVK_ANSI_9),
            key("0", kVK_ANSI_0), key("-", kVK_ANSI_Minus), key("=", kVK_ANSI_Equal), key("delete", kVK_Delete, units: 1.5),
        ],
        [
            key("tab", kVK_Tab, units: 1.5), key("Q", kVK_ANSI_Q), key("W", kVK_ANSI_W), key("E", kVK_ANSI_E), key("R", kVK_ANSI_R),
            key("T", kVK_ANSI_T), key("Y", kVK_ANSI_Y), key("U", kVK_ANSI_U), key("I", kVK_ANSI_I), key("O", kVK_ANSI_O),
            key("P", kVK_ANSI_P), key("[", kVK_ANSI_LeftBracket), key("]", kVK_ANSI_RightBracket), key("\\", kVK_ANSI_Backslash),
        ],
        [
            KeyboardKey(label: "caps", units: 1.75, role: .inert), key("A", kVK_ANSI_A), key("S", kVK_ANSI_S), key("D", kVK_ANSI_D),
            key("F", kVK_ANSI_F), key("G", kVK_ANSI_G), key("H", kVK_ANSI_H), key("J", kVK_ANSI_J), key("K", kVK_ANSI_K),
            key("L", kVK_ANSI_L), key(";", kVK_ANSI_Semicolon), key("'", kVK_ANSI_Quote), key("return", kVK_Return, units: 1.75),
        ],
        [
            KeyboardKey(label: "shift", units: 2.25, role: .modifier(.shift, .left)), key("Z", kVK_ANSI_Z), key("X", kVK_ANSI_X),
            key("C", kVK_ANSI_C), key("V", kVK_ANSI_V), key("B", kVK_ANSI_B), key("N", kVK_ANSI_N), key("M", kVK_ANSI_M),
            key(",", kVK_ANSI_Comma), key(".", kVK_ANSI_Period), key("/", kVK_ANSI_Slash),
            KeyboardKey(label: "shift", units: 2.25, role: .modifier(.shift, .right)),
        ],
        [
            KeyboardKey(label: "fn", role: .function),
            KeyboardKey(label: "⌃", role: .modifier(.control, .left)),
            KeyboardKey(label: "⌥", role: .modifier(.option, .left)),
            KeyboardKey(label: "⌘", units: 1.25, role: .modifier(.command, .left)),
            key("", kVK_Space, units: 5),
            KeyboardKey(label: "⌘", units: 1.25, role: .modifier(.command, .right)),
            KeyboardKey(label: "⌥", role: .modifier(.option, .right)),
            key("←", kVK_LeftArrow), key("↑", kVK_UpArrow), key("→", kVK_RightArrow),
        ],
    ]

    private static func key(_ label: String, _ code: Int, units: Double = 1) -> KeyboardKey {
        KeyboardKey(label: label, units: units, role: .key(UInt16(code)))
    }
}
