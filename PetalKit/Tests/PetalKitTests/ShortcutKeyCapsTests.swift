import Carbon.HIToolbox
import Shared
import Testing

struct ShortcutKeyCapsTests {
    @Test(arguments: [
        (chord(ModifierSet(option: .either), kVK_Space), ["⌥", "Space"]),
        (chord(ModifierSet(option: .right), kVK_Space), ["Right ⌥", "Space"]),
        (chord(ModifierSet(option: .left), kVK_Space), ["Left ⌥", "Space"]),
        (chord(ModifierSet(option: .either, shift: .either), kVK_Space), ["⌥", "⇧", "Space"]),
        (
            chord(ModifierSet(control: .either, option: .either, shift: .either, command: .either, function: true), kVK_Return),
            ["⌃", "⌥", "⇧", "⌘", "fn", "Return"]
        ),
        (chord(ModifierSet(control: .right, command: .left), kVK_Tab), ["Right ⌃", "Left ⌘", "Tab"]),
        (chord(ModifierSet(function: true)), ["fn"]),
        (chord(ModifierSet(command: .right)), ["Right ⌘"]),
        (chord(ModifierSet(shift: .left)), ["Left ⇧"]),
        (chord(ModifierSet(control: .either, option: .either)), ["⌃", "⌥"]),
        (chord(ModifierSet(control: .left, option: .left)), ["Left ⌃", "Left ⌥"]),
        (chord(ModifierSet(control: .either, function: true)), ["⌃", "fn"]),
        (.doubleTap(.function), ["fn", "fn"]),
        (.doubleTap(.modifier(.command, .either)), ["⌘", "⌘"]),
        (.doubleTap(.modifier(.shift, .right)), ["Right ⇧", "Right ⇧"]),
        (.doubleTap(.key(key(kVK_F13))), ["F13", "F13"]),
    ])
    func `a trigger shows its modifiers in the order control, option, shift, command, fn, then its key`(trigger: ShortcutTrigger, caps: [String]) {
        #expect(trigger.keyCaps { _ in nil } == caps)
    }

    @Test(arguments: [
        (kVK_Space, "Space"), (kVK_Return, "Return"), (kVK_Tab, "Tab"), (kVK_Delete, "Delete"), (kVK_Escape, "Esc"),
        (kVK_ForwardDelete, "Forward Delete"), (kVK_Help, "Help"), (kVK_Home, "Home"), (kVK_End, "End"),
        (kVK_PageUp, "Page Up"), (kVK_PageDown, "Page Down"),
        (kVK_LeftArrow, "←"), (kVK_RightArrow, "→"), (kVK_UpArrow, "↑"), (kVK_DownArrow, "↓"),
        (kVK_F1, "F1"), (kVK_F12, "F12"), (kVK_F13, "F13"), (kVK_F20, "F20"),
        (kVK_ANSI_Keypad0, "Keypad 0"), (kVK_ANSI_Keypad5, "Keypad 5"), (kVK_ANSI_Keypad9, "Keypad 9"),
        (kVK_ANSI_KeypadEnter, "Keypad Enter"), (kVK_ANSI_KeypadPlus, "Keypad +"), (kVK_ANSI_KeypadClear, "Keypad Clear"),
        (kVK_VolumeUp, "Volume Up"), (kVK_VolumeDown, "Volume Down"), (kVK_Mute, "Mute"),
        (kVK_JIS_Eisu, "英数"), (kVK_JIS_Kana, "かな"), (kVK_ContextualMenu, "Menu"),
    ])
    func `a special key has the same name under every layout`(keyCode: Int, name: String) {
        #expect(chord(ModifierSet(), keyCode).keyCaps { _ in "x" } == [name])
    }

    @Test(arguments: [("a", "A"), ("q", "Q"), ("ö", "Ö"), (";", ";"), ("5", "5"), ("ß", "ß"), ("ŉ", "ŉ")])
    func `a typing key shows what the keyboard layout prints on it, in upper case`(printed: String, cap: String) {
        let trigger = chord(ModifierSet(command: .either), kVK_ANSI_A)

        #expect(trigger.keyCaps { $0 == key(kVK_ANSI_A) ? printed : nil } == ["⌘", cap])
        #expect(ShortcutTrigger.doubleTap(.key(key(kVK_ANSI_A))).keyCaps { _ in printed } == [cap, cap])
    }

    @Test(arguments: [nil, "", " ", "\u{10}", "\u{1F}", "\u{7F}", "\u{1B}", "\u{200B}", "\u{A0}"])
    func `a key that the layout prints nothing visible on shows its key code`(printed: String?) {
        #expect(chord(ModifierSet(option: .either), kVK_ANSI_A).keyCaps { _ in printed } == ["⌥", "Key 0"])
    }

    @MainActor
    @Test
    func `the current layout names the keys that need no layout`() {
        #expect(chord(ModifierSet(option: .either, shift: .either), kVK_Space).keyCaps == ["⌥", "⇧", "Space"])
        #expect(ShortcutTrigger.doubleTap(.function).keyCaps == ["fn", "fn"])
    }

    @MainActor
    @Test
    func `the current layout prints one character on a letter key`() {
        let caps = chord(ModifierSet(command: .either), kVK_ANSI_A).keyCaps

        #expect(caps.first == "⌘")
        #expect(caps.last?.count == 1)
    }

    @MainActor
    @Test(arguments: ["US", "German", "French", "USInternational-PC", "Spanish-ISO", "Russian", "Greek", "Dvorak", "Turkish"])
    func `every key shows a visible label under a real layout, one character for one printed character`(layout: String) throws {
        let printing = try #require(KeyboardLayout(id: "com.apple.keylayout.\(layout)"))
        for code in 0 ... 127 where !(kVK_RightCommand ... kVK_Function).contains(code) && code != kVK_Command && code != kVK_Shift {
            let unnamed = chord(ModifierSet(), code).keyCaps { _ in nil } == ["Key \(code)"]
            let cap = try #require(chord(ModifierSet(), code).keyCaps(layoutName: printing.print).first)
            #expect(!cap.unicodeScalars.contains { $0.properties.generalCategory == .control }, "key \(code)")
            #expect(!cap.trimmingCharacters(in: .whitespaces).isEmpty, "key \(code)")
            if unnamed { #expect(cap.count == 1 || cap == "Key \(code)", "key \(code) shows \(cap)") }
        }
    }

    @MainActor
    @Test
    func `a German layout shows ß as ß`() throws {
        let german = try #require(KeyboardLayout(id: "com.apple.keylayout.German"))

        #expect(chord(ModifierSet(command: .either), kVK_ANSI_Minus).keyCaps(layoutName: german.print) == ["⌘", "ß"])
    }
}

/// Prints keys the way the vendored `keyToCharacter()` does, under a layout picked by id instead of the current one.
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
