import Carbon.HIToolbox
import CoreGraphics
import Shared
@testable import ShortcutClient
import Testing

struct ShortcutMatcherChordTests {
    @Test(arguments: keyedChords)
    func `a keyed chord presses on its key, releases once and swallows only its own key`(scenario: Scenario) {
        scenario.run()
    }

    @Test(arguments: modifierChords)
    func `a modifier-only chord waits out its settle window and gives way to a chord with anything else`(scenario: Scenario) {
        scenario.run()
    }

    @Test(arguments: postedEvents)
    func `an event that another app posts matches by its own flags and leaves the tracked modifiers alone`(scenario: Scenario) {
        scenario.run()
    }
}

private let keyedChords: [Scenario] = [
    Scenario("the key-down, its repeats and its key-up are swallowed", .rightOptionSpace, [
        .at(0, .press(.rightOption)),
        .at(0.1, .keyDown(kVK_Space), .pressed(.dictate, at: 0.1), swallow: true),
        .at(0.6, .keyRepeat(kVK_Space), swallow: true),
        .at(1, .keyUp(kVK_Space), .released(.dictate, at: 1), swallow: true),
        .at(1.1, .release(.rightOption)),
        .at(1.2, .keyDown(kVK_Space)),
        .at(1.3, .keyUp(kVK_Space)),
    ]),
    Scenario("the modifier released before the key releases once, and the key's later repeat and key-up stay swallowed", .rightOptionSpace, [
        .at(0, .press(.rightOption)),
        .at(0.1, .keyDown(kVK_Space), .pressed(.dictate, at: 0.1), swallow: true),
        .at(0.5, .release(.rightOption), .released(.dictate, at: 0.5)),
        .at(0.6, .keyRepeat(kVK_Space), swallow: true),
        .at(0.7, .keyUp(kVK_Space), swallow: true),
        .at(0.8, .keyDown(kVK_Space)),
    ]),
    Scenario("a chord that names one side rejects the wrong side, both sides, extra modifiers, Fn, and repeats", .rightOptionSpace, [
        .at(0, .press(.leftOption)),
        .at(0.1, .keyDown(kVK_Space)),
        .at(0.2, .press(.rightOption)),
        .at(0.3, .keyRepeat(kVK_Space)),
        .at(0.4, .keyUp(kVK_Space)),
        .at(0.5, .keyDown(kVK_Space)),
        .at(0.6, .keyUp(kVK_Space)),
        .at(0.7, .release(.leftOption)),
        .at(0.8, .press(.function)),
        .at(0.9, .keyDown(kVK_Space)),
        .at(1.0, .keyUp(kVK_Space)),
        .at(1.1, .release(.function)),
        .at(1.2, .press(.leftShift)),
        .at(1.3, .keyDown(kVK_Space)),
        .at(1.4, .keyUp(kVK_Space)),
    ]),
    Scenario("a sided chord is held by its named side whatever the other side does", .leftOptionSpace, [
        .at(0, .press(.leftOption)),
        .at(0.1, .keyDown(kVK_Space), .pressed(.dictate, at: 0.1), swallow: true),
        .at(0.2, .press(.rightOption)),
        .at(0.3, .release(.rightOption)),
        .at(0.4, .press(.rightOption)),
        .at(0.5, .release(.leftOption), .released(.dictate, at: 0.5)),
        .at(0.6, .keyUp(kVK_Space), swallow: true),
        .at(0.7, .release(.rightOption)),
    ]),
    Scenario("a modifier, a key or a media key added during the hold does not end it", .rightOptionSpace, [
        .at(0, .press(.rightOption)),
        .at(0.1, .keyDown(kVK_Space), .pressed(.dictate, at: 0.1), swallow: true),
        .at(0.2, .mediaKey),
        .at(0.3, .press(.leftShift)),
        .at(0.4, .keyDown(kVK_ANSI_A)),
        .at(0.5, .keyUp(kVK_ANSI_A)),
        .at(0.6, .release(.leftShift)),
        .at(1, .keyUp(kVK_Space), .released(.dictate, at: 1), swallow: true),
    ]),
    Scenario("a fresh key-down after a lost key-up reports the missed release first, and passes if modifiers no longer match", .rightOptionSpace, [
        .at(0, .press(.rightOption)),
        .at(0.1, .keyDown(kVK_Space), .pressed(.dictate, at: 0.1), swallow: true),
        .lost(at: 0.5, .keyUp(kVK_Space)),
        .at(2, .keyDown(kVK_Space), .released(.dictate, at: 2), .pressed(.dictate, at: 2), swallow: true),
        .lost(at: 2.5, .keyUp(kVK_Space)),
        .at(3, .press(.leftShift)),
        .at(3.5, .keyDown(kVK_Space), .released(.dictate, at: 3.5)),
        .at(3.8, .keyUp(kVK_Space)),
    ]),
    Scenario("a chord that requires Fn matches only while Fn is down", .fnSpace, [
        .at(0, .keyDown(kVK_Space)),
        .at(0.1, .keyUp(kVK_Space)),
        .at(1, .press(.function)),
        .at(1.1, .keyDown(kVK_Space), .pressed(.dictate, at: 1.1), swallow: true),
        .at(1.5, .release(.function), .released(.dictate, at: 1.5)),
        .at(1.6, .keyUp(kVK_Space), swallow: true),
    ]),
    Scenario("a chord on a key that macOS flags with Fn matches with Fn up and with Fn down", .rightControlF13, [
        .at(0, .press(.rightControl)),
        .at(0.1, .keyDown(kVK_F13), .pressed(.dictate, at: 0.1), swallow: true),
        .at(0.5, .keyUp(kVK_F13), .released(.dictate, at: 0.5), swallow: true),
        .at(1, .press(.function)),
        .at(1.1, .keyDown(kVK_F13), .pressed(.dictate, at: 1.1), swallow: true),
        .at(1.3, .release(.function)),
        .at(1.5, .keyUp(kVK_F13), .released(.dictate, at: 1.5), swallow: true),
    ]),
]

private let modifierChords: [Scenario] = [
    Scenario("Fn held past the settle window is pressed at its true time", .fn, [
        .at(0, .press(.function)),
        .at(0.125, .advance),
        .at(0.15, .advance, .pressed(.dictate, at: 0)),
        .at(2, .release(.function), .released(.dictate, at: 2)),
    ]),
    Scenario("a quick tap inside the window is pressed and released at its true times", .fn, [
        .at(1, .press(.function)),
        .at(1.1, .release(.function), .pressed(.dictate, at: 1), .released(.dictate, at: 1.1)),
    ]),
    Scenario("left Command alone rejects right Command and ends when left goes up even if right is down", .leftCommand, [
        .at(0, .press(.rightCommand)),
        .at(0.5, .advance),
        .at(1, .release(.rightCommand)),
        .at(2, .press(.leftCommand)),
        .at(2.15, .advance, .pressed(.dictate, at: 2)),
        .at(3.5, .press(.rightCommand)),
        .at(4, .release(.leftCommand), .released(.dictate, at: 4)),
        .at(4.1, .release(.rightCommand)),
    ]),
    Scenario("Control with Option presses on the second modifier whether held or tapped", .controlOption, [
        .at(0, .press(.leftControl)),
        .at(0.5, .advance),
        .at(1, .press(.rightOption)),
        .at(1.5, .advance, .pressed(.dictate, at: 1)),
        .at(2, .release(.leftControl), .released(.dictate, at: 2)),
        .at(2.1, .release(.rightOption)),
        .at(3, .press(.leftOption)),
        .at(3.05, .press(.leftControl)),
        .at(3.1, .release(.leftControl), .pressed(.dictate, at: 3.05), .released(.dictate, at: 3.1)),
        .at(3.12, .release(.leftOption)),
    ]),
    Scenario("a key inside the window discards the press", .fn, [
        .at(0, .press(.function)),
        .at(0.05, .keyDown(kVK_LeftArrow)),
        .at(0.1, .keyUp(kVK_LeftArrow)),
        .at(0.5, .advance),
        .at(1, .release(.function)),
    ]),
    Scenario("a media key or click inside the window discards right Command", .rightCommand, [
        .at(0, .press(.rightCommand)),
        .at(0.05, .mediaKey),
        .at(0.5, .advance),
        .at(1, .release(.rightCommand)),
        .at(2, .press(.rightCommand)),
        .at(2.05, .click),
        .at(2.5, .advance),
        .at(3, .release(.rightCommand)),
    ]),
    Scenario("another modifier group or the excluded side inside the window discards the press", .rightCommand, [
        .at(0, .press(.rightCommand)),
        .at(0.05, .press(.leftShift)),
        .at(0.5, .advance),
        .at(0.6, .release(.leftShift)),
        .at(1, .release(.rightCommand)),
        .at(2, .press(.rightCommand)),
        .at(2.05, .press(.leftCommand)),
        .at(2.5, .advance),
        .at(2.6, .release(.rightCommand)),
        .at(2.7, .release(.leftCommand)),
    ]),
    Scenario("a key, media key, click, or extra modifier inside the chord window abandons the press", .rightCommand, [
        .at(0, .press(.rightCommand)),
        .at(0.15, .advance, .pressed(.dictate, at: 0)),
        .at(0.5, .keyDown(kVK_ANSI_C), .abandoned(.dictate)),
        .at(0.6, .keyUp(kVK_ANSI_C)),
        .at(0.9, .release(.rightCommand)),
        .at(2, .press(.rightCommand)),
        .at(2.15, .advance, .pressed(.dictate, at: 2)),
        .at(2.5, .click, .abandoned(.dictate)),
        .at(2.9, .release(.rightCommand)),
        .at(4, .press(.rightCommand)),
        .at(4.15, .advance, .pressed(.dictate, at: 4)),
        .at(4.5, .mediaKey, .abandoned(.dictate)),
        .at(4.9, .release(.rightCommand)),
        .at(6, .press(.rightCommand)),
        .at(6.15, .advance, .pressed(.dictate, at: 6)),
        .at(6.5, .press(.leftCommand), .abandoned(.dictate)),
        .at(6.6, .release(.rightCommand)),
        .at(6.7, .release(.leftCommand)),
    ]),
    Scenario("a key, a media key, a click and a modifier after the chord window are ignored", .rightCommand, [
        .at(0, .press(.rightCommand)),
        .at(0.15, .advance, .pressed(.dictate, at: 0)),
        .at(1.5, .keyDown(kVK_ANSI_C)),
        .at(1.6, .keyUp(kVK_ANSI_C)),
        .at(1.8, .mediaKey),
        .at(2, .click),
        .at(2.5, .press(.leftShift)),
        .at(2.6, .release(.leftShift)),
        .at(3, .release(.rightCommand), .released(.dictate, at: 3)),
    ]),
    Scenario("a click never joins Fn alone", .fn, [
        .at(0, .press(.function)),
        .at(0.05, .click),
        .at(0.15, .advance, .pressed(.dictate, at: 0)),
        .at(0.5, .click),
        .at(1, .release(.function), .released(.dictate, at: 1)),
    ]),
    Scenario("a repeat of a key or media key that was already down does not join", .fn, [
        .at(0, .keyDown(kVK_ANSI_A)),
        .at(0.5, .press(.function)),
        .at(0.55, .keyRepeat(kVK_ANSI_A)),
        .at(0.58, .mediaKeyRepeat),
        .at(0.6, .keyUp(kVK_ANSI_A)),
        .at(0.7, .advance, .pressed(.dictate, at: 0.5)),
        .at(0.8, .release(.function), .released(.dictate, at: 0.8)),
    ]),
    Scenario("releasing into a match starts nothing", .controlOption, [
        .at(0, .press(.leftShift)),
        .at(0.1, .press(.leftControl)),
        .at(0.2, .press(.leftOption)),
        .at(0.3, .release(.leftShift)),
        .at(1, .advance),
        .at(1.1, .release(.leftOption)),
        .at(1.2, .release(.leftControl)),
    ]),
    Scenario("the other side joining an either-side chord keeps it held until both are up", .option, [
        .at(0, .press(.leftOption)),
        .at(0.05, .press(.rightOption)),
        .at(0.15, .advance, .pressed(.dictate, at: 0)),
        .at(0.5, .release(.leftOption)),
        .at(0.6, .press(.leftOption)),
        .at(0.7, .release(.rightOption)),
        .at(0.9, .release(.leftOption), .released(.dictate, at: 0.9)),
    ]),
    Scenario("events arriving past the deadline before any advance still report or abandon the press", .fn, [
        .at(0, .press(.function)),
        .at(0.5, .release(.function), .pressed(.dictate, at: 0), .released(.dictate, at: 0.5)),
        .at(1, .press(.function)),
        .at(1.15, .keyDown(kVK_LeftArrow), .pressed(.dictate, at: 1), .abandoned(.dictate)),
        .at(1.3, .release(.function)),
        .at(2, .press(.function)),
        .at(3.5, .keyDown(kVK_ANSI_A), .pressed(.dictate, at: 2)),
        .at(3.6, .keyUp(kVK_ANSI_A)),
        .at(4, .release(.function), .released(.dictate, at: 4)),
    ]),
    Scenario("with a settle window of zero the press is reported with the modifier-down", .fn, matcher: ShortcutMatcher(settleWindow: 0), [
        .at(1, .press(.function), .pressed(.dictate, at: 1)),
        .at(1.05, .keyDown(kVK_LeftArrow), .abandoned(.dictate)),
        .at(1.1, .release(.function)),
    ]),
]

private let postedEvents: [Scenario] = [
    Scenario("a key-down with an unsided flag rejects a sided chord and matches an either-side chord", .rightOptionSpace, [
        .at(0, .post(.keyDown(kVK_Space), flags: .maskAlternate)),
        .at(0.1, .post(.keyUp(kVK_Space), flags: .maskAlternate)),
    ]),
    Scenario("a key-down with an unsided flag matches an either-side chord and ignores held modifiers absent from its flags", .fnOptionSpace, [
        .at(0, .press(.function)),
        .at(0.1, .post(.keyDown(kVK_Space), flags: .maskAlternate), .pressed(.dictate, at: 0.1), swallow: true),
        .at(0.2, .post(.keyUp(kVK_Space), flags: .maskAlternate), .released(.dictate, at: 0.2), swallow: true),
    ]),
    Scenario("a key-down without the modifier or with only the Fn flag does not match", .fnSpace, [
        .at(0, .post(.keyDown(kVK_Space), flags: .maskSecondaryFn)),
        .at(0.1, .post(.keyUp(kVK_Space), flags: .maskSecondaryFn)),
        .at(0.2, .press(.function)),
        .at(0.3, .post(.keyDown(kVK_ANSI_A), flags: [])),
        .at(0.4, .post(.keyUp(kVK_ANSI_A), flags: [])),
        .at(0.5, .post(.keyDown(kVK_Space), flags: []), .pressed(.dictate, at: 0.5), swallow: true),
        .at(0.6, .post(.keyUp(kVK_Space), flags: []), .released(.dictate, at: 0.6), swallow: true),
    ]),
    Scenario("an unsided modifier event completes an either-side chord but not a sided chord", .option, [
        .at(0, .post(.modifier(.leftOption), flags: .maskAlternate)),
        .at(0.15, .advance, .pressed(.dictate, at: 0)),
        .at(1, .post(.modifier(.leftOption), flags: []), .released(.dictate, at: 1)),
    ]),
    Scenario("an unsided modifier event does not complete a chord that names a side", .rightCommand, [
        .at(0, .post(.modifier(.rightCommand), flags: .maskCommand)),
        .at(0.5, .advance),
        .at(1, .post(.modifier(.rightCommand), flags: [])),
    ]),
]
