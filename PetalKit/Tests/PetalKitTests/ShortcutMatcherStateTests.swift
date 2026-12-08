import Carbon.HIToolbox
import Shared
@testable import ShortcutClient
import Testing

struct ShortcutMatcherStateTests {
    @Test(arguments: triggerChanges)
    func `changing the triggers keeps an unchanged slot and abandons an engaged slot that changed`(scenario: Scenario) {
        scenario.run()
    }

    @Test(arguments: resyncs)
    func `a resync ends what the snapshot shows up and never presses`(scenario: Scenario) {
        scenario.run()
    }

    @Test
    func `the next deadline is the end of the settle window of a press that is not reported yet`() {
        var matcher = ShortcutMatcher(settleWindow: 0.25)
        var keyboard = ShortcutKeyboard()
        _ = matcher.setTriggers([.dictate: .fn])
        #expect(matcher.nextDeadline == nil)

        _ = matcher.handle(keyboard.press(.function, at: 2))
        #expect(matcher.nextDeadline == 2.25)
        #expect(matcher.advance(to: 2.125) == [])
        #expect(matcher.nextDeadline == 2.25)
        #expect(matcher.advance(to: 2.25) == [.pressed(.dictate, at: 2)])
        #expect(matcher.nextDeadline == nil)

        _ = matcher.handle(keyboard.release(.function, at: 3))
        _ = matcher.handle(keyboard.press(.function, at: 4))
        #expect(matcher.nextDeadline == 4.25)
        _ = matcher.handle(keyboard.press(key(kVK_LeftArrow), at: 4.125))
        #expect(matcher.nextDeadline == nil)
    }

    @Test
    func `the keys of interest are the swallowed keys and the key of a double-tap in its second press`() {
        var matcher = ShortcutMatcher()
        var keyboard = ShortcutKeyboard()
        _ = matcher.setTriggers([.dictate: .rightOptionSpace])
        #expect(matcher.keysOfInterest == [])

        _ = matcher.handle(keyboard.press(.rightOption, at: 0))
        _ = matcher.handle(keyboard.press(key(kVK_ANSI_A), at: 0.1))
        #expect(matcher.keysOfInterest == [])
        _ = matcher.handle(keyboard.press(key(kVK_Space), at: 0.2))
        #expect(matcher.keysOfInterest == [key(kVK_Space)])
        _ = matcher.handle(keyboard.release(.rightOption, at: 0.3))
        #expect(matcher.keysOfInterest == [key(kVK_Space)])
        _ = matcher.handle(keyboard.release(key(kVK_Space), at: 0.4))
        _ = matcher.handle(keyboard.release(key(kVK_ANSI_A), at: 0.5))
        #expect(matcher.keysOfInterest == [])

        _ = matcher.setTriggers([.dictate: .aTwice])
        _ = matcher.handle(keyboard.press(key(kVK_ANSI_A), at: 1))
        _ = matcher.handle(keyboard.release(key(kVK_ANSI_A), at: 1.1))
        #expect(matcher.keysOfInterest == [])
        _ = matcher.handle(keyboard.press(key(kVK_ANSI_A), at: 1.2))
        #expect(matcher.keysOfInterest == [key(kVK_ANSI_A)])
        _ = matcher.handle(keyboard.release(key(kVK_ANSI_A), at: 1.3))
        #expect(matcher.keysOfInterest == [])
    }

    @Test(arguments: [
        (nil, false, false),
        (ShortcutTrigger.fn, false, false),
        (.rightCommand, false, true),
        (.controlOption, false, true),
        (.fnControl, false, true),
        (.rightOptionSpace, true, false),
        (.fnSpace, true, false),
        (.commandTwice, false, false),
        (.fnTwice, false, false),
        (.aTwice, false, false),
    ] as [(ShortcutTrigger?, Bool, Bool)])
    func `only a keyed chord can swallow, and only a modifier-only chord that is not Fn alone wants clicks`(
        trigger: ShortcutTrigger?,
        canSwallow: Bool,
        wantsMouseDown: Bool
    ) {
        var matcher = ShortcutMatcher()
        _ = matcher.setTriggers(trigger.map { [.dictate: $0] } ?? [:])

        #expect(matcher.canSwallow == canSwallow)
        #expect(matcher.wantsMouseDown == wantsMouseDown)
    }
}

private let triggerChanges: [Scenario] = [
    Scenario("the same trigger keeps a keyed chord down", .rightOptionSpace, [
        .at(0, .press(.rightOption)),
        .at(0.1, .keyDown(kVK_Space), .pressed(.dictate, at: 0.1), swallow: true),
        .at(0.2, .setTriggers(.rightOptionSpace)),
        .at(0.5, .keyUp(kVK_Space), .released(.dictate, at: 0.5), swallow: true),
    ]),
    Scenario("a changed trigger abandons a keyed chord that is down and keeps its key swallowed", .rightOptionSpace, [
        .at(0, .press(.rightOption)),
        .at(0.1, .keyDown(kVK_Space), .pressed(.dictate, at: 0.1), swallow: true),
        .at(0.2, .setTriggers(.fn), .abandoned(.dictate)),
        .at(0.3, .keyRepeat(kVK_Space), swallow: true),
        .at(0.5, .keyUp(kVK_Space), swallow: true),
        .at(0.6, .release(.rightOption)),
    ]),
    Scenario("a removed trigger abandons a keyed chord that is down and keeps its key swallowed", .rightOptionSpace, [
        .at(0, .press(.rightOption)),
        .at(0.1, .keyDown(kVK_Space), .pressed(.dictate, at: 0.1), swallow: true),
        .at(0.2, .setTriggers(nil), .abandoned(.dictate)),
        .at(0.5, .keyUp(kVK_Space), swallow: true),
        .at(0.6, .setTriggers(.rightOptionSpace)),
        .at(0.7, .keyDown(kVK_Space), .pressed(.dictate, at: 0.7), swallow: true),
    ]),
    Scenario("the same trigger keeps a settling press", .fn, [
        .at(0, .press(.function)),
        .at(0.05, .setTriggers(.fn)),
        .at(0.15, .advance, .pressed(.dictate, at: 0)),
    ]),
    Scenario("a changed trigger drops a settling press without an event", .fn, [
        .at(0, .press(.function)),
        .at(0.05, .setTriggers(.rightCommand)),
        .at(0.5, .advance),
        .at(0.6, .release(.function)),
    ]),
    Scenario("a removed trigger drops a settling press without an event", .fn, [
        .at(0, .press(.function)),
        .at(0.05, .setTriggers(nil)),
        .at(0.5, .advance),
        .at(0.6, .release(.function)),
    ]),
    Scenario("the same trigger keeps a held chord", .fn, [
        .at(0, .press(.function)),
        .at(0.15, .advance, .pressed(.dictate, at: 0)),
        .at(0.5, .setTriggers(.fn)),
        .at(1, .release(.function), .released(.dictate, at: 1)),
    ]),
    Scenario("a changed trigger abandons a held chord", .fn, [
        .at(0, .press(.function)),
        .at(0.15, .advance, .pressed(.dictate, at: 0)),
        .at(0.5, .setTriggers(.rightCommand), .abandoned(.dictate)),
        .at(1, .release(.function)),
    ]),
    Scenario("a removed trigger abandons a held chord, and setting it again waits for a new press", .fn, [
        .at(0, .press(.function)),
        .at(0.15, .advance, .pressed(.dictate, at: 0)),
        .at(0.5, .setTriggers(nil), .abandoned(.dictate)),
        .at(0.6, .setTriggers(.fn)),
        .at(1, .advance),
        .at(1.1, .release(.function)),
        .at(2, .press(.function)),
        .at(2.5, .advance, .pressed(.dictate, at: 2)),
    ]),
    Scenario("the same trigger keeps a double-tap between its presses", .commandTwice, [
        .at(0, .press(.leftCommand)),
        .at(0.1, .release(.leftCommand)),
        .at(0.2, .setTriggers(.commandTwice)),
        .at(0.3, .press(.leftCommand), .pressed(.dictate, at: 0.3)),
        .at(0.4, .setTriggers(.commandTwice)),
        .at(0.5, .release(.leftCommand), .released(.dictate, at: 0.5)),
    ]),
    Scenario("a changed trigger abandons a double-tap in its second press", .commandTwice, [
        .at(0, .press(.leftCommand)),
        .at(0.1, .release(.leftCommand)),
        .at(0.3, .press(.leftCommand), .pressed(.dictate, at: 0.3)),
        .at(0.4, .setTriggers(.fnTwice), .abandoned(.dictate)),
        .at(0.5, .release(.leftCommand)),
    ]),
    Scenario("a removed trigger abandons a double-tap in its second press", .commandTwice, [
        .at(0, .press(.leftCommand)),
        .at(0.1, .release(.leftCommand)),
        .at(0.3, .press(.leftCommand), .pressed(.dictate, at: 0.3)),
        .at(0.4, .setTriggers(nil), .abandoned(.dictate)),
        .at(0.5, .release(.leftCommand)),
    ]),
    Scenario("a changed trigger drops a double-tap before its second press without an event", .commandTwice, [
        .at(0, .press(.leftCommand)),
        .at(0.1, .release(.leftCommand)),
        .at(0.2, .setTriggers(.fnTwice)),
        .at(0.25, .setTriggers(.commandTwice)),
        .at(0.3, .press(.leftCommand)),
        .at(0.4, .release(.leftCommand)),
    ]),
]

private let resyncs: [Scenario] = [
    Scenario("a keyed chord whose key and modifiers are still down stays down", .rightOptionSpace, [
        .at(0, .press(.rightOption)),
        .at(0.1, .keyDown(kVK_Space), .pressed(.dictate, at: 0.1), swallow: true),
        .at(1, .resync),
        .at(2, .keyUp(kVK_Space), .released(.dictate, at: 2), swallow: true),
    ]),
    Scenario("a keyed chord whose key went up unseen is released, and the key is no longer swallowed", .rightOptionSpace, [
        .at(0, .press(.rightOption)),
        .at(0.1, .keyDown(kVK_Space), .pressed(.dictate, at: 0.1), swallow: true),
        .lost(at: 0.5, .keyUp(kVK_Space)),
        .at(1, .resync, .released(.dictate, at: 1)),
        .lost(at: 1.5, .keyDown(kVK_Space)),
        .at(1.6, .keyRepeat(kVK_Space)),
        .at(1.7, .keyUp(kVK_Space)),
    ]),
    Scenario("a keyed chord whose modifier went up unseen is released, and the key that is still down stays swallowed", .rightOptionSpace, [
        .at(0, .press(.rightOption)),
        .at(0.1, .keyDown(kVK_Space), .pressed(.dictate, at: 0.1), swallow: true),
        .lost(at: 0.5, .release(.rightOption)),
        .at(1, .resync, .released(.dictate, at: 1)),
        .at(1.5, .keyRepeat(kVK_Space), swallow: true),
        .at(1.6, .keyUp(kVK_Space), swallow: true),
    ]),
    Scenario("a settling press is dropped even when the modifier is still down and the window has passed", .fn, [
        .at(0, .press(.function)),
        .at(0.5, .resync),
        .at(1, .advance),
        .at(1.1, .release(.function)),
        .at(2, .press(.function)),
        .at(2.5, .advance, .pressed(.dictate, at: 2)),
    ]),
    Scenario("a held chord whose modifiers are still down stays held", .fn, [
        .at(0, .press(.function)),
        .at(0.15, .advance, .pressed(.dictate, at: 0)),
        .at(1, .resync),
        .at(2, .release(.function), .released(.dictate, at: 2)),
    ]),
    Scenario("a held chord whose modifier went up unseen is released", .fn, [
        .at(0, .press(.function)),
        .at(0.15, .advance, .pressed(.dictate, at: 0)),
        .lost(at: 0.5, .release(.function)),
        .at(1, .resync, .released(.dictate, at: 1)),
        .at(2, .press(.function)),
        .at(2.5, .advance, .pressed(.dictate, at: 2)),
    ]),
    Scenario("a spent chord whose modifier went up unseen can start again", .fn, [
        .at(0, .press(.function)),
        .at(0.05, .keyDown(kVK_LeftArrow)),
        .at(0.1, .keyUp(kVK_LeftArrow)),
        .lost(at: 0.5, .release(.function)),
        .at(1, .resync),
        .at(2, .press(.function)),
        .at(2.5, .advance, .pressed(.dictate, at: 2)),
    ]),
    Scenario("a spent chord whose modifier is still down stays spent", .option, [
        .at(0, .press(.leftOption)),
        .at(0.05, .keyDown(kVK_ANSI_A)),
        .at(0.1, .keyUp(kVK_ANSI_A)),
        .at(1, .resync),
        .at(1.5, .press(.rightOption)),
        .at(2, .advance),
        .at(2.1, .release(.leftOption)),
        .at(2.2, .release(.rightOption)),
    ]),
    Scenario("a double-tap in its first press starts over", .commandTwice, [
        .at(0, .press(.leftCommand)),
        .at(0.05, .resync),
        .at(0.1, .release(.leftCommand)),
        .at(0.2, .press(.leftCommand)),
        .at(0.3, .release(.leftCommand)),
    ]),
    Scenario("a double-tap between its presses starts over", .commandTwice, [
        .at(0, .press(.leftCommand)),
        .at(0.1, .release(.leftCommand)),
        .at(0.15, .resync),
        .at(0.2, .press(.leftCommand)),
        .at(0.3, .release(.leftCommand)),
    ]),
    Scenario("a modifier double-tap in its second press that is still down stays pressed", .commandTwice, [
        .at(0, .press(.leftCommand)),
        .at(0.1, .release(.leftCommand)),
        .at(0.2, .press(.leftCommand), .pressed(.dictate, at: 0.2)),
        .at(1, .resync),
        .at(2, .release(.leftCommand), .released(.dictate, at: 2)),
    ]),
    Scenario("a modifier double-tap in its second press that went up unseen is released", .commandTwice, [
        .at(0, .press(.leftCommand)),
        .at(0.1, .release(.leftCommand)),
        .at(0.2, .press(.leftCommand), .pressed(.dictate, at: 0.2)),
        .lost(at: 0.5, .release(.leftCommand)),
        .at(1, .resync, .released(.dictate, at: 1)),
    ]),
    Scenario("a key double-tap in its second press that is still down stays pressed", .aTwice, [
        .at(0, .keyDown(kVK_ANSI_A)),
        .at(0.1, .keyUp(kVK_ANSI_A)),
        .at(0.2, .keyDown(kVK_ANSI_A), .pressed(.dictate, at: 0.2)),
        .at(1, .resync),
        .at(2, .keyUp(kVK_ANSI_A), .released(.dictate, at: 2)),
    ]),
    Scenario("a key double-tap in its second press that went up unseen is released", .aTwice, [
        .at(0, .keyDown(kVK_ANSI_A)),
        .at(0.1, .keyUp(kVK_ANSI_A)),
        .at(0.2, .keyDown(kVK_ANSI_A), .pressed(.dictate, at: 0.2)),
        .lost(at: 0.5, .keyUp(kVK_ANSI_A)),
        .at(1, .resync, .released(.dictate, at: 1)),
    ]),
    Scenario("the snapshot replaces the tracked modifiers", .fnSpace, [
        .lost(at: 0, .press(.function)),
        .at(0.1, .keyDown(kVK_Space)),
        .at(0.2, .keyUp(kVK_Space)),
        .at(1, .resync),
        .at(1.1, .keyDown(kVK_Space), .pressed(.dictate, at: 1.1), swallow: true),
        .at(1.2, .keyUp(kVK_Space), .released(.dictate, at: 1.2), swallow: true),
        .lost(at: 2, .release(.function)),
        .at(3, .resync),
        .at(3.1, .keyDown(kVK_Space)),
    ]),
]

private func key(_ code: Int) -> KeyCode {
    KeyCode(rawValue: UInt16(code))!
}
