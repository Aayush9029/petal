import Carbon.HIToolbox
import CoreGraphics
import Foundation
import Shared
@testable import ShortcutClient
import Testing

@Suite(.timeLimit(.minutes(1)))
struct EventTapHostTests {
    private let rig = EventTapRig()

    private static let keys = mask(.keyDown, .keyUp, .flagsChanged, CGEventType(rawValue: 14)!)
    private static let keysAndClicks = keys | mask(.leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel)

    @Test(arguments: [
        (ShortcutTrigger.fn, CGEventTapOptions.listenOnly, keys),
        (.rightCommand, .listenOnly, keysAndClicks),
        (.controlOption, .listenOnly, keysAndClicks),
        (.fnControl, .listenOnly, keysAndClicks),
        (.rightOptionSpace, .defaultTap, keys),
        (.fnSpace, .defaultTap, keys),
        (.commandTwice, .listenOnly, keys),
        (.fnTwice, .listenOnly, keys),
        (.aTwice, .listenOnly, keys),
    ])
    func `the tap swallows only for a chord with a key, and sees clicks and scrolling only for a modifier chord that is not Fn alone`(
        trigger: ShortcutTrigger,
        options: CGEventTapOptions,
        mask: CGEventMask
    ) {
        rig.serve(trigger)

        #expect(rig.taps == [FakeTapSystem.Tap(options: options, mask: mask, threadName: EventTapHost.threadName)])
    }

    @Test
    func `no trigger makes no tap, and neither does a trigger without Accessibility and without Input Monitoring`() {
        rig.serve(nil)
        rig.serve(.fn, accessibilityGranted: false)

        #expect(rig.taps == [])
    }

    @Test(arguments: [
        (ShortcutTrigger.fn, keys),
        (.rightCommand, keysAndClicks),
        (.rightOptionSpace, keys),
        (.commandTwice, keys),
    ])
    func `with Input Monitoring and without Accessibility the tap only listens`(trigger: ShortcutTrigger, mask: CGEventMask) {
        rig.system.update { $0.canListen = true }
        rig.serve(trigger, accessibilityGranted: false)

        #expect(rig.taps == [FakeTapSystem.Tap(options: .listenOnly, mask: mask, threadName: EventTapHost.threadName)])
    }

    @Test
    func `without Accessibility a chord with a key still fires, and its key passes`() {
        rig.system.update { $0.canListen = true }
        rig.serve(.rightOptionSpace, accessibilityGranted: false)

        rig.press(.rightOption)
        #expect(rig.keyDown(kVK_Space) == .pass)
        #expect(rig.keyRepeat(kVK_Space) == .pass)
        #expect(rig.keyUp(kVK_Space) == .pass)

        #expect(rig.events == [.pressed(.dictate, at: rig.now), .released(.dictate, at: rig.now)])
    }

    @Test
    func `losing Accessibility with Input Monitoring left keeps a held press on a tap that only listens`() {
        rig.system.update { $0.canListen = true }
        rig.serve(.rightOptionSpace)
        rig.press(.rightOption)
        #expect(rig.keyDown(kVK_Space) == .drop)

        rig.serve(.rightOptionSpace, accessibilityGranted: false)
        #expect(rig.taps.map(\.options) == [.defaultTap, .listenOnly])
        #expect(rig.taps.map(\.isRemoved) == [true, false])
        #expect(rig.keyUp(kVK_Space) == .pass)

        #expect(rig.events == [.pressed(.dictate, at: rig.now), .released(.dictate, at: rig.now)])
    }

    @Test
    func `the same triggers again keep the same tap`() {
        rig.serve(.rightOptionSpace)
        rig.serve(.rightOptionSpace)

        #expect(rig.taps.map(\.isRemoved) == [false])
    }

    @Test
    func `a trigger that needs another tap replaces the tap, and no trigger removes it`() {
        rig.serve(.fn)
        rig.serve(.rightOptionSpace)
        #expect(rig.taps.map(\.options) == [.listenOnly, .defaultTap])
        #expect(rig.taps.map(\.isRemoved) == [true, false])

        rig.serve(nil)
        #expect(rig.taps.map(\.isRemoved) == [true, true])
    }

    @Test
    func `a tap that the system refuses is tried again on the next serve`() {
        rig.system.update { $0.makesTaps = false }
        rig.serve(.fn)
        #expect(rig.taps == [])

        rig.system.update { $0.makesTaps = true }
        rig.serve(.fn)
        #expect(rig.taps.map(\.isRemoved) == [false])
    }

    @Test
    func `a lone modifier that is held is pressed by the settle timer and released by its release`() {
        rig.serve(.fn)

        #expect(rig.press(.function) == .pass)
        rig.wait(for: "the press") { !$0.events.isEmpty }
        #expect(rig.release(.function) == .pass)

        #expect(rig.events == [.pressed(.dictate, at: rig.now), .released(.dictate, at: rig.now)])
    }

    @Test
    func `a media key between the press and the release of a lone modifier discards the press`() {
        let rig = EventTapRig(settleWindow: 5)
        rig.serve(.fn)

        rig.press(.function)
        #expect(rig.mediaKey() == .pass)
        rig.release(.function)

        #expect(rig.events == [])
    }

    @Test
    func `the key of a chord is dropped with its repeats and its key-up, and nothing else is`() {
        rig.serve(.rightOptionSpace)

        #expect(rig.press(.rightOption) == .pass)
        #expect(rig.keyDown(kVK_ANSI_A) == .pass)
        #expect(rig.keyDown(kVK_Space) == .drop)
        #expect(rig.keyRepeat(kVK_Space) == .drop)
        #expect(rig.keyUp(kVK_Space) == .drop)
        #expect(rig.keyUp(kVK_ANSI_A) == .pass)
        #expect(rig.release(.rightOption) == .pass)

        #expect(rig.events == [.pressed(.dictate, at: rig.now), .released(.dictate, at: rig.now)])
    }

    @Test
    func `a chord whose trigger is removed while its key is down is abandoned, and the tap stays until the key-up`() {
        rig.serve(.rightOptionSpace)
        rig.press(.rightOption)
        rig.keyDown(kVK_Space)

        rig.serve(nil)
        #expect(rig.events == [.pressed(.dictate, at: rig.now), .abandoned(.dictate)])
        #expect(rig.taps.map(\.isRemoved) == [false])
        #expect(rig.keyRepeat(kVK_Space) == .drop)

        #expect(rig.keyUp(kVK_Space) == .drop)
        rig.wait(for: "the tap to go with the key-up") { $0.taps.map(\.isRemoved) == [true] }
    }

    @Test
    func `a swallowed key whose key-up never arrives keeps the tap only until the next serve`() {
        rig.serve(.rightOptionSpace)
        rig.press(.rightOption)
        rig.keyDown(kVK_Space)
        rig.serve(.fn)
        rig.serve(.fn)
        #expect(rig.taps.map(\.isRemoved) == [false])

        rig.keyUpUnseen(kVK_Space)
        rig.serve(.fn)
        #expect(rig.taps.map(\.options) == [.defaultTap, .listenOnly])
        #expect(rig.taps.map(\.isRemoved) == [true, false])

        rig.serve(.rightOptionSpace)
        rig.keyDown(kVK_Space)
        rig.serve(nil)
        rig.keyUpUnseen(kVK_Space)
        rig.serve(nil)
        #expect(rig.taps.map(\.isRemoved) == [true, true, true])
    }

    @Test
    func `a tap that stays for a swallowed key stops swallowing when that key goes up, though the key of a double-tap is down`() {
        rig.serve(.rightOptionSpace)
        rig.press(.rightOption)
        rig.keyDown(kVK_Space)
        rig.serve(.aTwice)
        rig.release(.rightOption)
        rig.keyDown(kVK_ANSI_A)
        rig.keyUp(kVK_ANSI_A)
        rig.keyDown(kVK_ANSI_A)
        #expect(rig.events == [.pressed(.dictate, at: rig.now), .abandoned(.dictate), .pressed(.dictate, at: rig.now)])

        #expect(rig.keyUp(kVK_Space) == .drop)
        rig.wait(for: "a tap that only listens") { $0.taps.map(\.options) == [.defaultTap, .listenOnly] }
        #expect(rig.taps.map(\.isRemoved) == [true, false])

        rig.keyUp(kVK_ANSI_A)
        #expect(rig.events.last == .released(.dictate, at: rig.now))
    }

    @Test
    func `a disable notice that finds the swallowed key up changes the tap at once`() {
        rig.serve(.rightOptionSpace)
        rig.press(.rightOption)
        rig.keyDown(kVK_Space)
        rig.serve(.fn)

        rig.keyUpUnseen(kVK_Space)
        rig.disableTap()

        rig.wait(for: "a tap that only listens") { $0.taps.map(\.options) == [.defaultTap, .listenOnly] }
        #expect(rig.taps.map(\.isRemoved) == [true, false])
    }

    @Test
    func `the settle timer that finds the tap disabled and the swallowed key up changes the tap at once`() {
        let rig = EventTapRig(settleWindow: 0.25)
        rig.serve(.rightOptionSpace)
        rig.press(.rightOption)
        rig.keyDown(kVK_Space)
        rig.serve(.fn)
        rig.release(.rightOption)

        rig.keyUpUnseen(kVK_Space)
        rig.pressThenDisableTapWithoutNotice(.function)

        rig.wait(for: "a tap that only listens") { $0.taps.map(\.options) == [.defaultTap, .listenOnly] }
        #expect(rig.taps.map(\.isRemoved) == [true, false])
        #expect(rig.events == [.pressed(.dictate, at: rig.now), .abandoned(.dictate)])
    }

    @Test
    func `losing Accessibility without Input Monitoring abandons a held press and removes the tap`() {
        rig.serve(.rightOptionSpace)
        rig.press(.rightOption)
        rig.keyDown(kVK_Space)

        rig.serve(.rightOptionSpace, accessibilityGranted: false)

        #expect(rig.events == [.pressed(.dictate, at: rig.now), .abandoned(.dictate)])
        #expect(rig.taps.map(\.isRemoved) == [true])
    }

    @Test
    func `a tap that the system disabled is enabled again, and a release that it missed is reported from the key state`() {
        rig.serve(.rightOptionSpace)
        rig.press(.rightOption)
        rig.keyDown(kVK_Space)

        rig.disableTap()
        #expect(rig.taps.map(\.isEnabled) == [true])
        #expect(rig.events == [.pressed(.dictate, at: rig.now)])

        rig.keyUpUnseen(kVK_Space)
        rig.system.update { $0.time += 1 }
        rig.disableTap()
        #expect(rig.taps.map(\.isEnabled) == [true])
        #expect(rig.events == [.pressed(.dictate, at: rig.now - 1), .released(.dictate, at: rig.now)])
    }

    @Test
    func `three disables within ten seconds keep the tap, and the fourth removes it and abandons the press`() {
        rig.serve(.rightOptionSpace)
        rig.press(.rightOption)
        rig.keyDown(kVK_Space)
        let pressed = ShortcutMatcher.Event.pressed(.dictate, at: rig.now)

        for _ in 1...3 {
            rig.disableTap()
            rig.system.update { $0.time += 3.3 }
        }
        rig.sync()
        #expect(rig.taps.map(\.isRemoved) == [false])
        #expect(rig.events == [pressed])

        rig.disableTap()
        #expect(rig.events == [pressed, .abandoned(.dictate)])
        rig.wait(for: "the tap to go") { $0.taps.map(\.isRemoved) == [true] }
    }

    @Test
    func `the limit counts the disables of the taps that came before`() {
        rig.serve(.fn)
        rig.disableTap()
        rig.disableTap()
        rig.serve(nil)
        rig.waitForThreadToEnd()
        rig.serve(.fn)
        #expect(rig.taps.map(\.isRemoved) == [true, false])

        rig.disableTap()
        rig.sync()
        #expect(rig.taps.map(\.isRemoved) == [true, false])

        rig.disableTap()
        rig.wait(for: "the second tap to go") { $0.taps.map(\.isRemoved) == [true, true] }
    }

    @Test
    func `after the limit removes the tap, no serve makes a tap for sixty seconds`() {
        rig.serve(.fn)
        for _ in 1...4 { rig.disableTap() }
        rig.wait(for: "the tap to go") { $0.taps.map(\.isRemoved) == [true] }
        rig.waitForThreadToEnd()

        rig.serve(.fn)
        rig.system.update { $0.time += 59.9 }
        rig.serve(.rightOptionSpace)
        #expect(rig.taps.count == 1)

        rig.system.update { $0.time += 0.2 }
        rig.serve(.rightOptionSpace)
        #expect(rig.taps.map(\.isRemoved) == [true, false])
    }

    @Test
    func `a serve that arrives with the fourth disable does not keep the disabled tap, and a serve after sixty seconds makes a new one`() {
        rig.serve(.fn)
        for _ in 1...3 { rig.disableTap() }

        rig.disableTap(thenServe: .fn)
        rig.wait(for: "the tap to go") { $0.taps.map(\.isRemoved) == [true] }
        rig.waitForThreadToEnd()

        rig.system.update { $0.time += 60.1 }
        rig.serve(.fn)
        #expect(rig.taps.map(\.isRemoved) == [true, false])
        #expect(rig.taps.last?.isEnabled == true)
    }

    @Test
    func `a fourth disable keeps the tap once the first is ten seconds old`() {
        rig.serve(.fn)

        for _ in 1...3 {
            rig.disableTap()
            rig.system.update { $0.time += 3.5 }
        }
        rig.disableTap()
        rig.sync()

        #expect(rig.taps.map(\.isRemoved) == [false])
        #expect(rig.taps.map(\.isEnabled) == [true])
    }

    @Test
    func `a tap that the system disabled without Accessibility goes on as a tap that only listens while Input Monitoring is granted`() {
        rig.system.update { $0.canListen = true }
        rig.serve(.rightOptionSpace)
        rig.press(.rightOption)
        rig.keyDown(kVK_Space)

        rig.system.update { $0.isTrusted = false }
        rig.disableTap()

        rig.wait(for: "a tap that only listens") { $0.taps.map(\.options) == [.defaultTap, .listenOnly] }
        #expect(rig.taps.map(\.isRemoved) == [true, false])
        #expect(rig.keyUp(kVK_Space) == .pass)
        #expect(rig.events == [.pressed(.dictate, at: rig.now), .released(.dictate, at: rig.now)])
    }

    @Test
    func `a tap that only listens stays through a disable without Accessibility, and does not begin to swallow`() {
        rig.system.update { $0.canListen = true }
        rig.serve(.rightOptionSpace, accessibilityGranted: false)

        rig.disableTap()
        rig.sync()
        #expect(rig.taps == [FakeTapSystem.Tap(options: .listenOnly, mask: Self.keys, threadName: EventTapHost.threadName)])

        rig.system.update { $0.isTrusted = false }
        rig.disableTap()
        rig.sync()
        #expect(rig.taps == [FakeTapSystem.Tap(options: .listenOnly, mask: Self.keys, threadName: EventTapHost.threadName)])
    }

    @Test
    func `a tap that the system disabled without either permission is removed, and its press is abandoned`() {
        rig.serve(.rightOptionSpace)
        rig.press(.rightOption)
        rig.keyDown(kVK_Space)

        rig.system.update { $0.isTrusted = false }
        rig.disableTap()

        #expect(rig.events == [.pressed(.dictate, at: rig.now), .abandoned(.dictate)])
        rig.wait(for: "the tap to go") { $0.taps.map(\.isRemoved) == [true] }
        #expect(rig.taps.map(\.isEnabled) == [false])
    }

    @Test
    func `the settle timer reports no press through a tap that the system disabled`() {
        let rig = EventTapRig(settleWindow: 0.25)
        rig.serve(.fn)
        rig.pressThenDisableTapWithoutNotice(.function)
        rig.releaseUnseen(.function)

        rig.wait(for: "the settle timer to ask whether the tap is enabled") { $0.enabledReads > 0 }
        rig.sync()
        #expect(rig.events == [])

        rig.disableTap()
        rig.press(.function)
        rig.wait(for: "the press after the tap is enabled again") { !$0.events.isEmpty }
        #expect(rig.events == [.pressed(.dictate, at: rig.now)])
    }

    @Test
    func `a release that the tap never saw ends a held trigger on the next serve of the same trigger`() {
        rig.serve(.aTwice)
        rig.keyDown(kVK_ANSI_A)
        rig.keyUp(kVK_ANSI_A)
        rig.keyDown(kVK_ANSI_A)
        rig.keyUpUnseen(kVK_ANSI_A)

        rig.serve(.aTwice)

        #expect(rig.events == [.pressed(.dictate, at: rig.now), .released(.dictate, at: rig.now)])
    }

    @Test
    func `granting Accessibility during a held chord passes the release whose key-down reached the app`() {
        rig.system.update { $0.canListen = true }
        rig.serve(.rightOptionSpace, accessibilityGranted: false)
        rig.press(.rightOption)
        #expect(rig.keyDown(kVK_Space) == .pass)

        rig.serve(.rightOptionSpace)

        #expect(rig.taps.map(\.options) == [.listenOnly, .defaultTap])
        #expect(rig.keyUp(kVK_Space) == .pass)
    }
}

private func mask(_ types: CGEventType...) -> CGEventMask {
    types.reduce(0) { $0 | 1 << CGEventMask($1.rawValue) }
}
