import Carbon.HIToolbox
import Shared
import ShortcutClient
import Testing

struct ShortcutKeyCapsTests {
    @Test
    func `modifiers appear in control, option, shift, command, fn order with sides and double-tap repetition`() {
        let cases: [(ShortcutTrigger, [String])] = [
            (chord(ModifierSet(option: .either), kVK_Space), ["⌥", "Space"]),
            (chord(ModifierSet(option: .right), kVK_Space), ["Right ⌥", "Space"]),
            (chord(ModifierSet(option: .left), kVK_Space), ["Left ⌥", "Space"]),
            (
                chord(ModifierSet(control: .either, option: .either, shift: .either, command: .either, function: true), kVK_Return),
                ["⌃", "⌥", "⇧", "⌘", "fn", "Return"]
            ),
            (chord(ModifierSet(control: .right, command: .left), kVK_Tab), ["Right ⌃", "Left ⌘", "Tab"]),
            (chord(ModifierSet(function: true)), ["fn"]),
            (chord(ModifierSet(control: .left, option: .left)), ["Left ⌃", "Left ⌥"]),
            (.doubleTap(.function), ["fn", "fn"]),
            (.doubleTap(.modifier(.shift, .right)), ["Right ⇧", "Right ⇧"]),
            (.doubleTap(.key(key(kVK_F13))), ["F13", "F13"]),
        ]
        for (trigger, caps) in cases {
            #expect(trigger.keyCaps { _ in nil } == caps)
        }
    }

    @Test
    func `special keys keep fixed names, typing keys uppercase layout output, and invisible characters fall back to key codes`() {
        let special: [(Int, String)] = [
            (kVK_Space, "Space"), (kVK_Return, "Return"), (kVK_Tab, "Tab"), (kVK_Delete, "Delete"), (kVK_Escape, "Esc"),
            (kVK_ForwardDelete, "Forward Delete"), (kVK_Home, "Home"), (kVK_PageUp, "Page Up"),
            (kVK_LeftArrow, "←"), (kVK_UpArrow, "↑"), (kVK_F1, "F1"), (kVK_F13, "F13"), (kVK_F20, "F20"),
            (kVK_ANSI_Keypad5, "Keypad 5"), (kVK_ANSI_KeypadEnter, "Keypad Enter"), (kVK_ANSI_KeypadClear, "Keypad Clear"),
            (kVK_VolumeUp, "Volume Up"), (kVK_Mute, "Mute"), (kVK_JIS_Eisu, "英数"), (kVK_JIS_Kana, "かな"), (kVK_ContextualMenu, "Menu"),
        ]
        for (code, name) in special {
            #expect(chord(ModifierSet(), code).keyCaps { _ in "x" } == [name])
        }

        for (printed, cap) in [("a", "A"), ("ö", "Ö"), (";", ";"), ("ß", "ß"), ("ŉ", "ŉ")] {
            #expect(chord(ModifierSet(command: .either), kVK_ANSI_A).keyCaps { $0 == key(kVK_ANSI_A) ? printed : nil } == ["⌘", cap])
            #expect(ShortcutTrigger.doubleTap(.key(key(kVK_ANSI_A))).keyCaps { _ in printed } == [cap, cap])
        }

        for invisible in [nil, "", " ", "\u{10}", "\u{7F}", "\u{1B}", "\u{200B}", "\u{A0}"] as [String?] {
            #expect(chord(ModifierSet(option: .either), kVK_ANSI_A).keyCaps { _ in invisible } == ["⌥", "Key 0"])
        }
    }

    @MainActor
    @Test(arguments: ["US", "German", "French", "USInternational-PC", "Spanish-ISO", "Russian", "Greek", "Dvorak", "Turkish"])
    func `every key shows a visible label under a real layout, one character for one printed character`(layout: String) throws {
        let printing = try #require(KeyboardLayout(id: "com.apple.keylayout.\(layout)"))
        for code in 0 ... 127 where !(kVK_RightCommand ... kVK_Function).contains(code) {
            let unnamed = chord(ModifierSet(), code).keyCaps { _ in nil } == ["Key \(code)"]
            let cap = try #require(chord(ModifierSet(), code).keyCaps(layoutName: printing.print).first)
            #expect(!cap.unicodeScalars.contains { $0.properties.generalCategory == .control }, "key \(code)")
            #expect(!cap.trimmingCharacters(in: .whitespaces).isEmpty, "key \(code)")
            if unnamed { #expect(cap.count == 1 || cap == "Key \(code)", "key \(code) shows \(cap)") }
        }
        if layout == "German" {
            #expect(chord(ModifierSet(command: .either), kVK_ANSI_Minus).keyCaps(layoutName: printing.print) == ["⌘", "ß"])
        }
    }

    @MainActor
    @Test
    func `the current layout labels special keys and single-character typing keys`() {
        #expect(chord(ModifierSet(option: .either, shift: .either), kVK_Space).keyCaps == ["⌥", "⇧", "Space"])
        let caps = chord(ModifierSet(command: .either), kVK_ANSI_A).keyCaps
        #expect(caps.first == "⌘")
        #expect(caps.last?.count == 1)
    }
}

/// Text Input Sources stop the process when called off the main thread.
@MainActor
private struct KeyboardLayout {
    private let source: TISInputSource

    init?(id: String) {
        let filter = [kTISPropertyInputSourceID as String: id] as CFDictionary
        guard let source = (TISCreateInputSourceList(filter, true)?.takeRetainedValue() as? [TISInputSource])?.first else { return nil }
        self.source = source
    }

    func print(_ key: KeyCode) -> String? {
        guard let pointer = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return nil }
        let layout = unsafeBitCast(CFDataGetBytePtr(unsafeBitCast(pointer, to: CFData.self)), to: UnsafePointer<UCKeyboardLayout>.self)
        var deadKeyState: UInt32 = 0
        var length = 0
        var characters = [UniChar](repeating: 0, count: 4)
        let error = UCKeyTranslate(
            layout, key.rawValue, UInt16(kUCKeyActionDisplay), 0, UInt32(LMGetKbdType()),
            OptionBits(kUCKeyTranslateNoDeadKeysBit), &deadKeyState, 4, &length, &characters
        )
        return error == noErr ? String(utf16CodeUnits: characters, count: length) : nil
    }
}

private func chord(_ modifiers: ModifierSet, _ keyCode: Int? = nil) -> ShortcutTrigger {
    .chord(KeyChord(modifiers: modifiers, key: keyCode.map(key))!)
}

private func key(_ code: Int) -> KeyCode {
    KeyCode(rawValue: UInt16(code))!
}
