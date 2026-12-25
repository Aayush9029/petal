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
}

private let triggerChanges: [Scenario] = [
    Scenario("the same trigger keeps a keyed chord, settling press, or double-tap active", .rightOptionSpace, [
        .at(0, .press(.rightOption)),
        .at(0.1, .keyDown(kVK_Space), .pressed(.dictate, at: 0.1), swallow: true),
        .at(0.2, .setTriggers(.rightOptionSpace)),
        .at(0.5, .keyUp(kVK_Space), .released(.dictate, at: 0.5), swallow: true),
    ]),
    Scenario("a changed or removed trigger abandons a keyed chord while keeping its key swallowed until key-up", .rightOptionSpace, [
        .at(0, .press(.rightOption)),
        .at(0.1, .keyDown(kVK_Space), .pressed(.dictate, at: 0.1), swallow: true),
        .at(0.2, .setTriggers(nil), .abandoned(.dictate)),
        .at(0.3, .keyRepeat(kVK_Space), swallow: true),
        .at(0.5, .keyUp(kVK_Space), swallow: true),
        .at(0.6, .setTriggers(.rightOptionSpace)),
        .at(0.7, .keyDown(kVK_Space), .pressed(.dictate, at: 0.7), swallow: true),
    ]),
    Scenario("a changed trigger drops a settling press silently, and abandons a held modifier chord", .fn, [
        .at(0, .press(.function)),
        .at(0.05, .setTriggers(.rightCommand)),
        .at(0.5, .advance),
        .at(0.6, .release(.function)),
        .at(1, .setTriggers(.fn)),
        .at(1.1, .press(.function)),
        .at(1.3, .advance, .pressed(.dictate, at: 1.1)),
        .at(1.5, .setTriggers(nil), .abandoned(.dictate)),
        .at(1.6, .setTriggers(.fn)),
        .at(2, .advance),
        .at(2.1, .release(.function)),
    ]),
    Scenario("a double-tap survives the same trigger, drops between presses on change, and abandons if engaged", .commandTwice, [
        .at(0, .press(.leftCommand)),
        .at(0.1, .release(.leftCommand)),
        .at(0.2, .setTriggers(.commandTwice)),
        .at(0.3, .press(.leftCommand), .pressed(.dictate, at: 0.3)),
        .at(0.4, .setTriggers(.fnTwice), .abandoned(.dictate)),
        .at(0.5, .release(.leftCommand)),
        .at(1, .setTriggers(.commandTwice)),
        .at(1.1, .press(.leftCommand)),
        .at(1.2, .release(.leftCommand)),
        .at(1.25, .setTriggers(.fnTwice)),
        .at(1.3, .setTriggers(.commandTwice)),
        .at(1.35, .press(.leftCommand)),
        .at(1.4, .release(.leftCommand)),
    ]),
]

private let resyncs: [Scenario] = [
    Scenario("a keyed chord stays down if held, releases and stops swallowing on unseen key-up, or keeps swallowing on unseen modifier-up", .rightOptionSpace, [
        .at(0, .press(.rightOption)),
        .at(0.1, .keyDown(kVK_Space), .pressed(.dictate, at: 0.1), swallow: true),
        .at(0.5, .resync),
        .lost(at: 0.6, .release(.rightOption)),
        .at(1, .resync, .released(.dictate, at: 1)),
        .at(1.5, .keyRepeat(kVK_Space), swallow: true),
        .at(1.6, .keyUp(kVK_Space), swallow: true),
        .at(2, .press(.rightOption)),
        .at(2.1, .keyDown(kVK_Space), .pressed(.dictate, at: 2.1), swallow: true),
        .lost(at: 2.5, .keyUp(kVK_Space)),
        .at(3, .resync, .released(.dictate, at: 3)),
        .lost(at: 3.5, .keyDown(kVK_Space)),
        .at(3.6, .keyUp(kVK_Space)),
    ]),
    Scenario("a settling press is dropped on resync and a held modifier chord releases on unseen release", .fn, [
        .at(0, .press(.function)),
        .at(0.5, .resync),
        .at(1, .advance),
        .at(1.1, .release(.function)),
        .at(2, .press(.function)),
        .at(2.15, .advance, .pressed(.dictate, at: 2)),
        .at(2.5, .resync),
        .lost(at: 2.6, .release(.function)),
        .at(3, .resync, .released(.dictate, at: 3)),
    ]),
    Scenario("a spent chord stays spent while held and clears on unseen release", .option, [
        .at(0, .press(.leftOption)),
        .at(0.05, .keyDown(kVK_ANSI_A)),
        .at(0.1, .keyUp(kVK_ANSI_A)),
        .at(1, .resync),
        .at(1.5, .press(.rightOption)),
        .at(2, .advance),
        .lost(at: 2.1, .release(.leftOption)),
        .lost(at: 2.2, .release(.rightOption)),
        .at(2.5, .resync),
        .at(3, .press(.leftOption)),
        .at(3.5, .advance, .pressed(.dictate, at: 3)),
    ]),
    Scenario("a double-tap resets before the second press and releases if its second press went up unseen", .commandTwice, [
        .at(0, .press(.leftCommand)),
        .at(0.1, .release(.leftCommand)),
        .at(0.15, .resync),
        .at(0.2, .press(.leftCommand)),
        .at(0.3, .release(.leftCommand)),
        .at(0.4, .press(.leftCommand), .pressed(.dictate, at: 0.4)),
        .at(0.5, .resync),
        .lost(at: 0.6, .release(.leftCommand)),
        .at(1, .resync, .released(.dictate, at: 1)),
    ]),
    Scenario("a key double-tap in its second press releases on unseen key-up", .aTwice, [
        .at(0, .keyDown(kVK_ANSI_A)),
        .at(0.1, .keyUp(kVK_ANSI_A)),
        .at(0.2, .keyDown(kVK_ANSI_A), .pressed(.dictate, at: 0.2)),
        .at(0.5, .resync),
        .lost(at: 0.6, .keyUp(kVK_ANSI_A)),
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
