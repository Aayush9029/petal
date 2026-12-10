import AppKit
import Carbon.HIToolbox
@preconcurrency @testable import KeyboardShortcuts
import Testing

@MainActor
@Suite(.serialized)
struct HotKeyRegistrationTests {
    let shortcut = KeyboardShortcuts.Shortcut(
        carbonKeyCode: kVK_F20,
        carbonModifiers: controlKey | optionKey | shiftKey | cmdKey
    )

    @Test
    func `a hot key registered without a name survives the removal of a named shortcut with the same keys`() throws {
        let registration = try #require(
            KeyboardShortcuts.registerHotKey(shortcut, onKeyDown: {}, onKeyUp: {})
        )
        defer { registration.unregister() }

        CarbonKeyboardShortcuts.unregister(shortcut)

        #expect(registration.isRegistered)
    }

    @Test
    func `a hot key registered without a name is released to the system while a menu tracks and taken back when it closes`() throws {
        let registration = try #require(
            KeyboardShortcuts.registerHotKey(shortcut, onKeyDown: {}, onKeyUp: {})
        )
        defer { registration.unregister() }
        #expect(registeringAgain(shortcut) == eventHotKeyExistsErr)

        NotificationCenter.default.post(name: NSMenu.didBeginTrackingNotification, object: nil)
        #expect(registeringAgain(shortcut) == noErr)
        NotificationCenter.default.post(name: NSMenu.didEndTrackingNotification, object: nil)
        #expect(registeringAgain(shortcut) == eventHotKeyExistsErr)

        #expect(registration.isRegistered)
    }

    @Test
    func `unregistering a hot key removes only that hot key`() throws {
        let other = KeyboardShortcuts.Shortcut(
            carbonKeyCode: kVK_F19,
            carbonModifiers: controlKey | optionKey | shiftKey | cmdKey
        )
        let first = try #require(KeyboardShortcuts.registerHotKey(shortcut, onKeyDown: {}, onKeyUp: {}))
        let second = try #require(KeyboardShortcuts.registerHotKey(other, onKeyDown: {}, onKeyUp: {}))
        defer { second.unregister() }

        first.unregister()
        first.unregister()

        #expect(!first.isRegistered)
        #expect(second.isRegistered)
    }

    private func registeringAgain(_ shortcut: KeyboardShortcuts.Shortcut) -> OSStatus {
        // Carbon refuses a second hot key on the same keys in one process, so this fails while the first is live.
        var probe: EventHotKeyRef?
        let status = RegisterEventHotKey(
            UInt32(shortcut.carbonKeyCode),
            UInt32(shortcut.carbonModifiers),
            EventHotKeyID(signature: 0x5052_4F42, id: 1),
            GetEventDispatcherTarget(),
            0,
            &probe
        )
        if let probe { UnregisterEventHotKey(probe) }
        return status
    }
}
