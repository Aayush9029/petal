import Carbon.HIToolbox
import Dependencies
import Foundation
import Sharing
@testable import Shared
import Testing

struct LegacyShortcutMigrationTests {
    @Test(arguments: [
        (legacy(mode: nil), optionSpace),
        (legacy(mode: "combo"), optionSpace),
        (legacy(mode: nil, doubleTapKey: kVK_RightCommand), optionSpace),
        (legacy(mode: "combo", combo: combo(kVK_Space, optionKey)), optionSpace),
        (legacy(mode: nil, combo: combo(kVK_F5, cmdKey)), chord(ModifierSet(command: .either), kVK_F5)),
        (legacy(mode: "combo", combo: combo(kVK_ANSI_A, shiftKey)), chord(ModifierSet(shift: .either), kVK_ANSI_A)),
        (legacy(mode: "combo", combo: combo(kVK_Space, controlKey)), chord(ModifierSet(control: .either), kVK_Space)),
        (
            legacy(mode: "combo", doubleTapKey: kVK_ANSI_Z, combo: combo(kVK_ANSI_D, cmdKey | shiftKey | optionKey | controlKey)),
            chord(ModifierSet(control: .either, option: .either, shift: .either, command: .either), kVK_ANSI_D)
        ),
        (legacy(mode: "combo", combo: combo(kVK_F13, 0)), chord(ModifierSet(), kVK_F13)),
        (legacy(mode: nil, combo: .cleared), .off),
        (legacy(mode: "combo", doubleTapKey: kVK_RightCommand, combo: .cleared), .off),
        (legacy(mode: "combo", combo: .stored("not json")), .off),
        (legacy(mode: "combo", combo: combo(kVK_Command, cmdKey)), .off),
        (legacy(mode: "combo", combo: .unreadable), .off),
        (legacy(mode: "doubleTap", doubleTapKey: kVK_RightCommand, combo: .cleared), doubleTap(.modifier(.command, .either))),
        (legacy(mode: "doubleTap", doubleTapKey: kVK_Command, combo: .cleared), doubleTap(.modifier(.command, .either))),
        (legacy(mode: "doubleTap", doubleTapKey: kVK_Shift, combo: .cleared), doubleTap(.modifier(.shift, .either))),
        (legacy(mode: "doubleTap", doubleTapKey: kVK_CapsLock, combo: .cleared), .off),
        (legacy(mode: "doubleTap", doubleTapKey: kVK_Option, combo: .cleared), doubleTap(.modifier(.option, .either))),
        (legacy(mode: "doubleTap", doubleTapKey: kVK_Control, combo: .cleared), doubleTap(.modifier(.control, .either))),
        (legacy(mode: "doubleTap", doubleTapKey: kVK_RightShift, combo: .cleared), doubleTap(.modifier(.shift, .either))),
        (legacy(mode: "doubleTap", doubleTapKey: kVK_RightOption, combo: .cleared), doubleTap(.modifier(.option, .either))),
        (legacy(mode: "doubleTap", doubleTapKey: kVK_RightControl, combo: .cleared), doubleTap(.modifier(.control, .either))),
        (legacy(mode: "doubleTap", doubleTapKey: kVK_Function, combo: .cleared), doubleTap(.function)),
        (legacy(mode: "doubleTap", doubleTapKey: kVK_ANSI_A, combo: .cleared), doubleTap(.key(key(kVK_ANSI_A)))),
        (legacy(mode: "doubleTap", doubleTapKey: kVK_F13, combo: combo(kVK_Space, optionKey)), doubleTap(.key(key(kVK_F13)))),
        (legacy(mode: "doubleTap", doubleTapKey: -1, combo: .cleared), .off),
        (legacy(mode: "doubleTap", combo: combo(kVK_Space, optionKey)), .off),
        (legacy(mode: "doubleTap", doubleTapKey: 70000), .off),
        (LegacyShortcutDefaults(triggerMode: "doubleTap", doubleTapKey: Data("garbage".utf8), combo: .cleared), .off),
        (LegacyShortcutDefaults(triggerMode: "doubleTap", doubleTapKey: Data(#"{"keyCode":0}"#.utf8), combo: .cleared), .off),
        (legacy(mode: "pushToTalk", doubleTapKey: kVK_ANSI_A, combo: .cleared), .off),
        (legacy(mode: "pushToTalk", doubleTapKey: kVK_ANSI_A), optionSpace),
        (legacy(mode: "pushToTalk", combo: combo(kVK_F5, cmdKey)), chord(ModifierSet(command: .either), kVK_F5)),
    ])
    func `each legacy shortcut migrates to the trigger that behaved the same way`(legacy: LegacyShortcutDefaults, expected: ShortcutSetting) {
        #expect(ShortcutSetting(legacy: legacy) == expected)
    }

    @Test
    func `a fresh install gets Option-Space and stores it`() throws {
        let migrated = try readingSharedKey { _ in }

        #expect(migrated.setting == optionSpace)
        #expect(migrated.stored.flatMap(ShortcutSetting.init(rawValue:)) == optionSpace)
    }

    @Test
    func `a stored combo that the old release could not read stays without a shortcut`() throws {
        let migrated = try readingSharedKey { $0.set(true, forKey: "KeyboardShortcuts_pushToTalk") }

        #expect(migrated.setting == .off)
    }

    @Test
    func `a setting written by a later release is kept, and the legacy shortcut serves until it can be read`() throws {
        let later = #"{"kind":"chord","modifiers":{"option":"either","function":false},"button":3}"#
        let migrated = try readingSharedKey {
            $0.set(later, forKey: "push_to_talk_shortcut")
            $0.set(#"{"carbonKeyCode":96,"carbonModifiers":256}"#, forKey: "KeyboardShortcuts_pushToTalk")
        }

        #expect(migrated.setting == chord(ModifierSet(command: .either), kVK_F5))
        #expect(migrated.stored == later)
    }

    @Test
    func `the shared key migrates once and leaves the legacy keys for a downgrade`() throws {
        let suite = UUID().uuidString
        let store = try #require(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        let rightCommandData = Data(#"{"keyCode":54,"isModifier":true}"#.utf8)
        store.set("doubleTap", forKey: "shortcut_trigger_mode")
        store.set(rightCommandData, forKey: "double_tap_key")
        store.set(false, forKey: "KeyboardShortcuts_pushToTalk")
        let commandTwice = doubleTap(.modifier(.command, .either))

        withDependencies {
            $0.defaultAppStorage = store
        } operation: {
            do {
                @Shared(.pushToTalkShortcut) var shortcut
                #expect(shortcut == commandTwice)
            }
            let stored = store.object(forKey: "push_to_talk_shortcut") as? String
            #expect(stored.flatMap(ShortcutSetting.init(rawValue:)) == commandTwice)
            #expect(store.string(forKey: "shortcut_trigger_mode") == "doubleTap")
            #expect(store.data(forKey: "double_tap_key") == rightCommandData)
            #expect(store.object(forKey: "KeyboardShortcuts_pushToTalk") as? Bool == false)

            store.set("combo", forKey: "shortcut_trigger_mode")
            #expect(ShortcutSetting.legacyPushToTalk == .off)
            store.set(#"{"carbonKeyCode":96,"carbonModifiers":256}"#, forKey: "KeyboardShortcuts_pushToTalk")
            #expect(ShortcutSetting.legacyPushToTalk == chord(ModifierSet(command: .either), kVK_F5))
            do {
                @Shared(.pushToTalkShortcut) var shortcut
                #expect(shortcut == commandTwice)
            }
        }
    }
}

private let optionSpace = chord(ModifierSet(option: .either), kVK_Space)

private func readingSharedKey(after seed: (UserDefaults) -> Void) throws -> (setting: ShortcutSetting, stored: String?) {
    let suite = UUID().uuidString
    let store = try #require(UserDefaults(suiteName: suite))
    defer { store.removePersistentDomain(forName: suite) }
    seed(store)
    return withDependencies {
        $0.defaultAppStorage = store
    } operation: {
        @Shared(.pushToTalkShortcut) var shortcut
        return (shortcut, store.object(forKey: "push_to_talk_shortcut") as? String)
    }
}

private func legacy(mode: String?, doubleTapKey keyCode: Int? = nil, combo: LegacyShortcutDefaults.Combo = .absent) -> LegacyShortcutDefaults {
    let isModifier = (54...63).contains(keyCode ?? -1)
    return LegacyShortcutDefaults(
        triggerMode: mode,
        doubleTapKey: keyCode.map { Data(#"{"keyCode":\#($0),"isModifier":\#(isModifier)}"#.utf8) },
        combo: combo
    )
}

private func combo(_ keyCode: Int, _ carbonModifiers: Int) -> LegacyShortcutDefaults.Combo {
    .stored(#"{"carbonKeyCode":\#(keyCode),"carbonModifiers":\#(carbonModifiers)}"#)
}

private func key(_ code: Int) -> KeyCode {
    KeyCode(rawValue: UInt16(code))!
}

private func chord(_ modifiers: ModifierSet, _ keyCode: Int) -> ShortcutSetting {
    .on(.chord(KeyChord(modifiers: modifiers, key: key(keyCode))))
}

private func doubleTap(_ single: SingleKey) -> ShortcutSetting {
    .on(.doubleTap(single))
}
