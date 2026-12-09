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
        .at(0.7, .keyRepeat(kVK_Space), swallow: true),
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
        .at(0.9, .keyUp(kVK_Space)),
    ]),
    Scenario("the wrong side does not match", .rightOptionSpace, [
        .at(0, .press(.leftOption)),
        .at(0.1, .keyDown(kVK_Space)),
        .at(0.6, .keyRepeat(kVK_Space)),
        .at(0.7, .keyUp(kVK_Space)),
    ]),
    Scenario("both sides down do not match a chord that names one side", .rightOptionSpace, [
        .at(0, .press(.rightOption)),
        .at(0.05, .press(.leftOption)),
        .at(0.1, .keyDown(kVK_Space)),
        .at(0.2, .keyUp(kVK_Space)),
    ]),
    Scenario("a chord that names the left side matches the left key alone", .leftOptionSpace, [
        .at(0, .press(.rightOption)),
        .at(0.1, .keyDown(kVK_Space)),
        .at(0.2, .keyUp(kVK_Space)),
        .at(0.3, .press(.leftOption)),
        .at(0.4, .keyDown(kVK_Space)),
        .at(0.5, .keyUp(kVK_Space)),
        .at(0.6, .release(.rightOption)),
        .at(0.7, .keyDown(kVK_Space), .pressed(.dictate, at: 0.7), swallow: true),
        .at(0.8, .keyUp(kVK_Space), .released(.dictate, at: 0.8), swallow: true),
    ]),
    Scenario("a chord that names the left side is held by the left key, whatever the right key does", .leftOptionSpace, [
        .at(0, .press(.leftOption)),
        .at(0.1, .keyDown(kVK_Space), .pressed(.dictate, at: 0.1), swallow: true),
        .at(0.2, .press(.rightOption)),
        .at(0.3, .release(.rightOption)),
        .at(0.4, .press(.rightOption)),
        .at(0.5, .release(.leftOption), .released(.dictate, at: 0.5)),
        .at(0.6, .keyUp(kVK_Space), swallow: true),
        .at(0.7, .release(.rightOption)),
    ]),
    Scenario("an extra modifier group does not match", .rightOptionSpace, [
        .at(0, .press(.leftShift)),
        .at(0.05, .press(.rightOption)),
        .at(0.1, .keyDown(kVK_Space)),
        .at(0.2, .keyUp(kVK_Space)),
    ]),
    Scenario("Fn held does not match a chord without Fn", .rightOptionSpace, [
        .at(0, .press(.function)),
        .at(0.05, .press(.rightOption)),
        .at(0.1, .keyDown(kVK_Space)),
        .at(0.2, .keyUp(kVK_Space)),
    ]),
    Scenario("another key does not match", .rightOptionSpace, [
        .at(0, .press(.rightOption)),
        .at(0.1, .keyDown(kVK_ANSI_A)),
        .at(0.2, .keyUp(kVK_ANSI_A)),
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
    Scenario("a fresh key-down after a key-up that never arrived reports the missed release first", .rightOptionSpace, [
        .at(0, .press(.rightOption)),
        .at(0.1, .keyDown(kVK_Space), .pressed(.dictate, at: 0.1), swallow: true),
        .lost(at: 0.5, .keyUp(kVK_Space)),
        .at(2, .keyDown(kVK_Space), .released(.dictate, at: 2), .pressed(.dictate, at: 2), swallow: true),
        .at(2.5, .keyUp(kVK_Space), .released(.dictate, at: 2.5), swallow: true),
    ]),
    Scenario("a fresh key-down that no longer matches reports the missed release and passes", .rightOptionSpace, [
        .at(0, .press(.rightOption)),
        .at(0.1, .keyDown(kVK_Space), .pressed(.dictate, at: 0.1), swallow: true),
        .lost(at: 0.5, .keyUp(kVK_Space)),
        .at(1, .press(.leftShift)),
        .at(2, .keyDown(kVK_Space), .released(.dictate, at: 2)),
        .at(2.3, .keyRepeat(kVK_Space)),
        .at(2.5, .keyUp(kVK_Space)),
    ]),
    Scenario("a repeat never presses", .rightOptionSpace, [
        .at(0, .keyDown(kVK_Space)),
        .at(0.2, .press(.rightOption)),
        .at(0.5, .keyRepeat(kVK_Space)),
        .at(0.6, .keyUp(kVK_Space)),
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
        .at(0.5, .advance),
        .at(2, .release(.function), .released(.dictate, at: 2)),
    ]),
    Scenario("a quick tap inside the window is pressed and released at its true times", .fn, [
        .at(1, .press(.function)),
        .at(1.1, .release(.function), .pressed(.dictate, at: 1), .released(.dictate, at: 1.1)),
        .at(1.3, .press(.function)),
        .at(1.4, .release(.function), .pressed(.dictate, at: 1.3), .released(.dictate, at: 1.4)),
    ]),
    Scenario("right Command alone, held", .rightCommand, [
        .at(0, .press(.rightCommand)),
        .at(0.15, .advance, .pressed(.dictate, at: 0)),
        .at(1, .release(.rightCommand), .released(.dictate, at: 1)),
    ]),
    Scenario("the other side of a chord that names a side starts nothing", .rightCommand, [
        .at(0, .press(.leftCommand)),
        .at(0.5, .advance),
        .at(1, .release(.leftCommand)),
    ]),
    Scenario("left Command alone is pressed by the left key and not by the right key", .leftCommand, [
        .at(0, .press(.rightCommand)),
        .at(0.5, .advance),
        .at(1, .release(.rightCommand)),
        .at(2, .press(.leftCommand)),
        .at(2.15, .advance, .pressed(.dictate, at: 2)),
        .at(3, .release(.leftCommand), .released(.dictate, at: 3)),
    ]),
    Scenario("left Command alone ends when the left key goes up, though the right key is down", .leftCommand, [
        .at(0, .press(.leftCommand)),
        .at(0.15, .advance, .pressed(.dictate, at: 0)),
        .at(1.5, .press(.rightCommand)),
        .at(2, .release(.leftCommand), .released(.dictate, at: 2)),
        .at(2.1, .release(.rightCommand)),
    ]),
    Scenario("the right key inside the window discards a press of left Command alone", .leftCommand, [
        .at(0, .press(.leftCommand)),
        .at(0.05, .press(.rightCommand)),
        .at(0.5, .advance),
        .at(0.6, .release(.rightCommand)),
        .at(1, .advance),
        .at(1.1, .release(.leftCommand)),
    ]),
    Scenario("Control with Option is pressed when the second modifier goes down", .controlOption, [
        .at(0, .press(.leftControl)),
        .at(0.5, .advance),
        .at(1, .press(.rightOption)),
        .at(1.5, .advance, .pressed(.dictate, at: 1)),
        .at(2, .release(.leftControl), .released(.dictate, at: 2)),
        .at(2.1, .release(.rightOption)),
    ]),
    Scenario("Control with Option, tapped", .controlOption, [
        .at(0, .press(.leftOption)),
        .at(0.05, .press(.leftControl)),
        .at(0.1, .release(.leftControl), .pressed(.dictate, at: 0.05), .released(.dictate, at: 0.1)),
        .at(0.12, .release(.leftOption)),
    ]),
    Scenario("a key inside the window discards the press, so Fn with an arrow starts nothing", .fn, [
        .at(0, .press(.function)),
        .at(0.05, .keyDown(kVK_LeftArrow)),
        .at(0.1, .keyUp(kVK_LeftArrow)),
        .at(0.5, .advance),
        .at(0.6, .keyDown(kVK_RightArrow)),
        .at(0.7, .keyUp(kVK_RightArrow)),
        .at(1, .release(.function)),
    ]),
    Scenario("a key inside the window discards the press, so right Command with C starts nothing", .rightCommand, [
        .at(0, .press(.rightCommand)),
        .at(0.1, .keyDown(kVK_ANSI_C)),
        .at(0.14, .keyUp(kVK_ANSI_C)),
        .at(0.2, .release(.rightCommand)),
    ]),
    Scenario("a media key inside the window discards the press, so Fn with a volume key starts nothing", .fn, [
        .at(0, .press(.function)),
        .at(0.05, .mediaKey),
        .at(0.12, .release(.function)),
        .at(0.5, .advance),
    ]),
    Scenario("a media key inside the window discards the press of a chord that is held on", .rightCommand, [
        .at(0, .press(.rightCommand)),
        .at(0.05, .mediaKey),
        .at(0.5, .advance),
        .at(1, .release(.rightCommand)),
    ]),
    Scenario("a click inside the window discards the press", .rightCommand, [
        .at(0, .press(.rightCommand)),
        .at(0.05, .click),
        .at(0.5, .advance),
        .at(1, .release(.rightCommand)),
    ]),
    Scenario("another modifier group inside the window discards the press", .rightCommand, [
        .at(0, .press(.rightCommand)),
        .at(0.05, .press(.leftShift)),
        .at(0.5, .advance),
        .at(0.6, .release(.leftShift)),
        .at(1, .advance),
        .at(1.1, .release(.rightCommand)),
    ]),
    Scenario("the excluded side inside the window discards the press", .rightCommand, [
        .at(0, .press(.rightCommand)),
        .at(0.05, .press(.leftCommand)),
        .at(0.5, .advance),
        .at(0.6, .release(.rightCommand)),
        .at(0.7, .release(.leftCommand)),
    ]),
    Scenario("a key after the window and inside the chord window abandons the press", .fn, [
        .at(0, .press(.function)),
        .at(0.15, .advance, .pressed(.dictate, at: 0)),
        .at(0.5, .keyDown(kVK_LeftArrow), .abandoned(.dictate)),
        .at(0.6, .keyUp(kVK_LeftArrow)),
        .at(0.7, .keyDown(kVK_LeftArrow)),
        .at(0.8, .keyUp(kVK_LeftArrow)),
        .at(0.9, .release(.function)),
        .at(1, .press(.function)),
        .at(1.5, .advance, .pressed(.dictate, at: 1)),
        .at(3, .release(.function), .released(.dictate, at: 3)),
    ]),
    Scenario("a media key after the window and inside the chord window abandons the press", .fn, [
        .at(0, .press(.function)),
        .at(0.15, .advance, .pressed(.dictate, at: 0)),
        .at(0.5, .mediaKey, .abandoned(.dictate)),
        .at(0.9, .release(.function)),
    ]),
    Scenario("a click after the window and inside the chord window abandons the press", .rightCommand, [
        .at(0, .press(.rightCommand)),
        .at(0.15, .advance, .pressed(.dictate, at: 0)),
        .at(0.5, .click, .abandoned(.dictate)),
        .at(0.9, .release(.rightCommand)),
    ]),
    Scenario("another modifier group after the window and inside the chord window abandons the press", .controlOption, [
        .at(0, .press(.leftControl)),
        .at(0.1, .press(.leftOption)),
        .at(0.3, .advance, .pressed(.dictate, at: 0.1)),
        .at(0.5, .press(.leftShift), .abandoned(.dictate)),
        .at(0.6, .release(.leftShift)),
        .at(0.7, .advance),
        .at(0.8, .release(.leftOption)),
        .at(0.9, .release(.leftControl)),
    ]),
    Scenario("the excluded side after the window and inside the chord window abandons the press", .rightCommand, [
        .at(0, .press(.rightCommand)),
        .at(0.15, .advance, .pressed(.dictate, at: 0)),
        .at(0.5, .press(.leftCommand), .abandoned(.dictate)),
        .at(0.6, .release(.rightCommand)),
        .at(0.7, .release(.leftCommand)),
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
    Scenario("a repeat of a key that was already down does not join", .fn, [
        .at(0, .keyDown(kVK_ANSI_A)),
        .at(0.5, .press(.function)),
        .at(0.55, .keyRepeat(kVK_ANSI_A)),
        .at(0.6, .keyUp(kVK_ANSI_A)),
        .at(0.7, .advance, .pressed(.dictate, at: 0.5)),
        .at(0.8, .release(.function), .released(.dictate, at: 0.8)),
    ]),
    Scenario("a repeat of a media key that was already down does not join", .fn, [
        .at(0, .mediaKey),
        .at(0.5, .press(.function)),
        .at(0.55, .mediaKeyRepeat),
        .at(0.7, .advance, .pressed(.dictate, at: 0.5)),
        .at(0.75, .mediaKeyRepeat),
        .at(0.8, .release(.function), .released(.dictate, at: 0.8)),
    ]),
    Scenario("a modifier that is already down keeps the chord from starting", .fn, [
        .at(0, .press(.leftShift)),
        .at(0.1, .press(.function)),
        .at(0.5, .advance),
        .at(0.6, .release(.function)),
    ]),
    Scenario("the other side already held keeps a chord that names a side from starting", .rightCommand, [
        .at(0, .press(.leftCommand)),
        .at(0.1, .press(.rightCommand)),
        .at(0.5, .advance),
        .at(0.6, .release(.leftCommand)),
        .at(1, .advance),
        .at(1.1, .release(.rightCommand)),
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
    Scenario("a release that arrives before any advance still reports the press", .fn, [
        .at(0, .press(.function)),
        .at(0.5, .release(.function), .pressed(.dictate, at: 0), .released(.dictate, at: 0.5)),
    ]),
    Scenario("a key that arrives at the deadline before any advance abandons the press", .fn, [
        .at(0, .press(.function)),
        .at(0.15, .keyDown(kVK_LeftArrow), .pressed(.dictate, at: 0), .abandoned(.dictate)),
        .at(0.3, .release(.function)),
    ]),
    Scenario("a key that arrives after the chord window before any advance reports the press and is ignored", .fn, [
        .at(0, .press(.function)),
        .at(1.5, .keyDown(kVK_ANSI_A), .pressed(.dictate, at: 0)),
        .at(1.6, .keyUp(kVK_ANSI_A)),
        .at(2, .release(.function), .released(.dictate, at: 2)),
    ]),
    Scenario("with a settle window of zero the press is reported with the modifier-down", .fn, matcher: ShortcutMatcher(settleWindow: 0), [
        .at(1, .press(.function), .pressed(.dictate, at: 1)),
        .at(1.05, .keyDown(kVK_LeftArrow), .abandoned(.dictate)),
        .at(1.1, .release(.function)),
        .at(2, .press(.function), .pressed(.dictate, at: 2)),
        .at(4, .release(.function), .released(.dictate, at: 4)),
    ]),
]

private let postedEvents: [Scenario] = [
    Scenario("a key-down with a modifier flag and no side bit does not match a chord that names a side", .rightOptionSpace, [
        .at(0, .post(.keyDown(kVK_Space), flags: .maskAlternate)),
        .at(0.1, .post(.keyUp(kVK_Space), flags: .maskAlternate)),
    ]),
    Scenario("a key-down with a modifier flag and no side bit matches an either-side chord", .fnOptionSpace, [
        .at(0, .press(.function)),
        .at(0.1, .post(.keyDown(kVK_Space), flags: .maskAlternate), .pressed(.dictate, at: 0.1), swallow: true),
        .at(0.2, .post(.keyUp(kVK_Space), flags: .maskAlternate), .released(.dictate, at: 0.2), swallow: true),
    ]),
    Scenario("a key-down without the modifier does not match because the user holds the modifier", .rightOptionSpace, [
        .at(0, .press(.rightOption)),
        .at(0.1, .post(.keyDown(kVK_Space), flags: [])),
        .at(0.2, .post(.keyUp(kVK_Space), flags: [])),
    ]),
    Scenario("the Fn flag on a key-down does not stand for Fn held", .fnSpace, [
        .at(0, .post(.keyDown(kVK_Space), flags: .maskSecondaryFn)),
        .at(0.1, .post(.keyUp(kVK_Space), flags: .maskSecondaryFn)),
    ]),
    Scenario("a key event does not move the tracked modifiers", .fnSpace, [
        .at(0, .press(.function)),
        .at(0.1, .post(.keyDown(kVK_ANSI_A), flags: [])),
        .at(0.2, .post(.keyUp(kVK_ANSI_A), flags: [])),
        .at(0.3, .post(.keyDown(kVK_Space), flags: []), .pressed(.dictate, at: 0.3), swallow: true),
        .at(0.4, .post(.click, flags: [])),
        .at(0.5, .press(.leftShift)),
        .at(0.6, .post(.keyUp(kVK_Space), flags: []), .released(.dictate, at: 0.6), swallow: true),
    ]),
    Scenario("a modifier event with no side bit completes an either-side chord", .option, [
        .at(0, .post(.modifier(.leftOption), flags: .maskAlternate)),
        .at(0.15, .advance, .pressed(.dictate, at: 0)),
        .at(1, .post(.modifier(.leftOption), flags: []), .released(.dictate, at: 1)),
    ]),
    Scenario("a modifier event with no side bit does not complete a chord that names a side", .rightCommand, [
        .at(0, .post(.modifier(.rightCommand), flags: .maskCommand)),
        .at(0.5, .advance),
        .at(1, .post(.modifier(.rightCommand), flags: [])),
    ]),
]
