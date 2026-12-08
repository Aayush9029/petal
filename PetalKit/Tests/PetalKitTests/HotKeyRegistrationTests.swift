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
    func `a hot key registered without a name follows menu tracking and is restored when the menu closes`() throws {
        let registration = try #require(
            KeyboardShortcuts.registerHotKey(shortcut, onKeyDown: {}, onKeyUp: {})
        )
        defer { registration.unregister() }

        NotificationCenter.default.post(name: NSMenu.didBeginTrackingNotification, object: nil)
        #expect(KeyboardShortcuts.isMenuOpen)
        NotificationCenter.default.post(name: NSMenu.didEndTrackingNotification, object: nil)
        #expect(!KeyboardShortcuts.isMenuOpen)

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
}
