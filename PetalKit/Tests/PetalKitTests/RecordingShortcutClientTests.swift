import Carbon.HIToolbox
import Dependencies
import Foundation
import KeyboardShortcuts
import Sharing
@testable import Shared
import Testing

@MainActor
struct RecordingShortcutClientTests {
    @Test(arguments: [
        (
            RecordedShortcut.combo(keyCode: kVK_Space, carbonModifiers: optionKey, displayNames: ["⌥", "␣"]),
            ShortcutSetting.on(.chord(KeyChord(modifiers: ModifierSet(option: .either), key: key(kVK_Space))))
        ),
        (
            .combo(keyCode: kVK_F5, carbonModifiers: cmdKey | controlKey, displayNames: ["⌃", "⌘", "F5"]),
            .on(.chord(KeyChord(modifiers: ModifierSet(control: .either, command: .either), key: key(kVK_F5))))
        ),
        (.singleKey(keyCode: kVK_Command, isModifier: true, displayName: "⌘"), .on(.doubleTap(.modifier(.command, .either)))),
        (.singleKey(keyCode: kVK_Function, isModifier: true, displayName: "fn"), .on(.doubleTap(.function))),
        (.singleKey(keyCode: kVK_ANSI_A, isModifier: false, displayName: "A"), .on(.doubleTap(.key(key(kVK_ANSI_A))))),
        (.unconfigured, .off),
    ])
    func `a recorded shortcut is stored as its setting and shown again as recorded`(recorded: RecordedShortcut, setting: ShortcutSetting) {
        withStore {
            let client = RecordingShortcutClient.liveValue
            client.record(recorded)
            @SharedReader(.pushToTalkShortcut) var stored

            #expect(stored == setting)
            #expect(client.current() == recorded)
        }
    }

    @Test
    func `a right-side modifier is stored for either side, as the legacy listener read it`() {
        withStore {
            let client = RecordingShortcutClient.liveValue
            client.record(.singleKey(keyCode: kVK_RightOption, isModifier: true, displayName: "⌥"))
            @SharedReader(.pushToTalkShortcut) var stored

            #expect(stored == .on(.doubleTap(.modifier(.option, .either))))
            #expect(client.current() == .singleKey(keyCode: kVK_Option, isModifier: true, displayName: "⌥"))
        }
    }

    @Test(arguments: [
        ShortcutSetting.on(.doubleTap(.modifier(.command, .right))),
        .on(.chord(SingleKey.function.chord)),
        .on(.chord(KeyChord(modifiers: ModifierSet(option: .left), key: key(kVK_Space)))),
        .on(.chord(KeyChord(modifiers: ModifierSet(function: true), key: key(kVK_ANSI_A)))),
    ])
    func `a setting the recorder cannot record shows as unconfigured`(setting: ShortcutSetting) {
        withStore {
            @Shared(.pushToTalkShortcut) var stored
            $stored.withLock { $0 = setting }

            #expect(RecordingShortcutClient.liveValue.current() == .unconfigured)
        }
    }

    @Test
    func `the dictation shortcut conflicts with a paste shortcut only when both are the same hot key`() {
        let optionSpace = ShortcutSetting.on(.chord(KeyChord(modifiers: ModifierSet(option: .either), key: key(kVK_Space))))

        #expect(optionSpace.conflicts(with: KeyboardShortcuts.Shortcut(carbonKeyCode: kVK_Space, carbonModifiers: optionKey)))
        #expect(!optionSpace.conflicts(with: KeyboardShortcuts.Shortcut(carbonKeyCode: kVK_Space, carbonModifiers: optionKey | shiftKey)))
        #expect(!optionSpace.conflicts(with: KeyboardShortcuts.Shortcut(carbonKeyCode: kVK_ANSI_V, carbonModifiers: optionKey)))
        #expect(!ShortcutSetting.on(.doubleTap(.key(key(kVK_Space)))).conflicts(with: KeyboardShortcuts.Shortcut(carbonKeyCode: kVK_Space)))
        #expect(!ShortcutSetting.off.conflicts(with: KeyboardShortcuts.Shortcut(carbonKeyCode: kVK_Space, carbonModifiers: optionKey)))
    }

    private func withStore(_ operation: () -> Void) {
        let suite = UUID().uuidString
        let store = UserDefaults(suiteName: suite)!
        defer { store.removePersistentDomain(forName: suite) }
        withDependencies {
            $0.defaultAppStorage = store
        } operation: {
            operation()
        }
    }
}

private func key(_ code: Int) -> KeyCode {
    KeyCode(rawValue: UInt16(code))!
}
