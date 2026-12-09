import Carbon.HIToolbox
import Shared
@testable import ShortcutClient
import Testing

struct ShortcutRecordingTests {
    @Test(arguments: keyedChords)
    func `a key pressed with a modifier is stored at once`(scenario: RecordingScenario) {
        scenario.run()
    }

    @Test(arguments: modifierChords)
    func `modifiers pressed alone are stored with their exact sides`(scenario: RecordingScenario) {
        scenario.run()
    }

    @Test(arguments: singlePresses)
    func `a single press waits for a second press before it is stored`(scenario: RecordingScenario) {
        scenario.run()
    }

    @Test(arguments: doubleTaps)
    func `the same press twice within the interval is a double-tap`(scenario: RecordingScenario) {
        scenario.run()
    }

    @Test(arguments: doubleTapsRuledOut)
    func `a press between the two presses rules out a double-tap, as it does in the matcher`(scenario: RecordingScenario) {
        scenario.run()
    }

    @Test(arguments: refusals)
    func `a trigger that dictation refuses stores nothing and shows the hint`(scenario: RecordingScenario) {
        scenario.run()
    }

    @Test(arguments: keysTaken)
    func `a key that went down without reaching the recorder stores nothing and shows the hint`(scenario: RecordingScenario) {
        scenario.run()
    }

    @Test(arguments: refusalsThatLast)
    func `after a refusal while a modifier is held, no shortcut without a key begins until every modifier is up`(scenario: RecordingScenario) {
        scenario.run()
    }

    @Test(arguments: [keyedChords, modifierChords, singlePresses, doubleTaps, doubleTapsRuledOut, refusals, refusalsThatLast, endings].joined())
    func `a system key-down count that never moves changes nothing`(scenario: RecordingScenario) {
        scenario.run(systemCountsKeyDowns: false)
    }

    @Test(arguments: endings)
    func `Escape alone cancels, and Tab alone moves focus on without storing`(scenario: RecordingScenario) {
        scenario.run()
    }

    @Test
    func `the deadline is the end of the wait for a second press, and there is none otherwise`() {
        var keyboard = ShortcutKeyboard()
        var recording = ShortcutRecording(action: .dictate, doubleTapInterval: 0.5)
        #expect(recording.nextDeadline == nil)

        recording.handle(keyboard.press(.function, at: 1))
        #expect(recording.nextDeadline == nil)
        recording.handle(keyboard.release(.function, at: 1.25))
        #expect(recording.nextDeadline == 1.75)

        recording.advance(to: 1.75)
        #expect(recording.status == .recorded(ModifierSet(function: true)))
        #expect(recording.nextDeadline == nil)
    }

    @Test
    func `nothing changes a recording that has ended`() {
        var keyboard = ShortcutKeyboard()
        var recording = ShortcutRecording(action: .dictate)
        recording.handle(keyboard.press(.leftOption, at: 0))
        recording.handle(keyboard.press(KeyCode(rawValue: UInt16(kVK_Space))!, at: 0.1))
        let ended = recording

        recording.handle(keyboard.release(KeyCode(rawValue: UInt16(kVK_Space))!, at: 0.2))
        recording.handle(keyboard.release(.leftOption, at: 0.3))
        recording.handle(keyboard.press(.function, at: 0.4))
        recording.handle(keyboard.release(.function, at: 0.5))
        recording.advance(to: 5)

        #expect(recording == ended)
        #expect(recording.status == .recorded(ModifierSet(option: .either), kVK_Space))
    }
}

private let fn = ModifierSet(function: true)

private let keyedChords: [RecordingScenario] = [
    RecordingScenario("Fn with Escape is a chord, not a cancel", [
        .at(0, .press(.function), .showing(fn)),
        .at(0.1, .keyDown(kVK_Escape), .recorded(fn, kVK_Escape)),
    ]),
    RecordingScenario("Option-Space with the left Option is stored for either side", [
        .at(0, .press(.leftOption), .showing(ModifierSet(option: .either))),
        .at(0.2, .keyDown(kVK_Space), .recorded(ModifierSet(option: .either), kVK_Space)),
    ]),
    RecordingScenario("Option-Space with the right Option is stored for the right side", [
        .at(0, .press(.rightOption), .showing(ModifierSet(option: .right))),
        .at(0.2, .keyDown(kVK_Space), .recorded(ModifierSet(option: .right), kVK_Space)),
    ]),
    RecordingScenario("a group with both of its keys down is stored for either side", [
        .at(0, .press(.rightOption), .showing(ModifierSet(option: .right))),
        .at(0.1, .press(.leftOption), .showing(ModifierSet(option: .either))),
        .at(0.2, .keyDown(kVK_Space), .recorded(ModifierSet(option: .either), kVK_Space)),
    ]),
    RecordingScenario("each group gets its own side", [
        .at(0, .press(.leftCommand), .showing(ModifierSet(command: .either))),
        .at(0.1, .press(.rightShift), .showing(ModifierSet(shift: .right, command: .either))),
        .at(0.2, .press(.rightControl), .showing(ModifierSet(control: .right, shift: .right, command: .either))),
        .at(0.3, .keyDown(kVK_ANSI_D), .recorded(ModifierSet(control: .right, shift: .right, command: .either), kVK_ANSI_D)),
    ]),
    RecordingScenario("Shift counts inside a chord that has another modifier", [
        .at(0, .press(.leftOption), .showing(ModifierSet(option: .either))),
        .at(0.1, .press(.leftShift), .showing(ModifierSet(option: .either, shift: .either))),
        .at(0.2, .keyDown(kVK_Space), .recorded(ModifierSet(option: .either, shift: .either), kVK_Space)),
    ]),
    RecordingScenario("Fn counts inside a chord", [
        .at(0, .press(.function), .showing(fn)),
        .at(0.2, .keyDown(kVK_Space), .recorded(fn, kVK_Space)),
    ]),
    RecordingScenario("Fn with Option and a letter", [
        .at(0, .press(.function), .showing(fn)),
        .at(0.1, .press(.leftOption), .showing(ModifierSet(option: .either, function: true))),
        .at(0.2, .keyDown(kVK_ANSI_A), .recorded(ModifierSet(option: .either, function: true), kVK_ANSI_A)),
    ]),
    RecordingScenario("a key that macOS flags with Fn stores no Fn", [
        .at(0, .press(.rightControl), .showing(ModifierSet(control: .right))),
        .at(0.2, .keyDown(kVK_F13), .recorded(ModifierSet(control: .right), kVK_F13)),
    ]),
    RecordingScenario("a key pressed while two modifiers are down makes a keyed chord, not a chord of the modifiers", [
        .at(0, .press(.leftControl), .showing(ModifierSet(control: .either))),
        .at(0.1, .press(.leftOption), .showing(ModifierSet(control: .either, option: .either))),
        .at(0.5, .keyDown(kVK_Space), .recorded(ModifierSet(control: .either, option: .either), kVK_Space)),
    ]),
    RecordingScenario("a key pressed while one modifier is held for a long time still makes a keyed chord", [
        .at(0, .press(.rightCommand), .showing(ModifierSet(command: .right))),
        .at(3, .keyDown(kVK_ANSI_C), .recorded(ModifierSet(command: .right), kVK_ANSI_C)),
    ]),
    RecordingScenario("Escape with a modifier is a chord", [
        .at(0, .press(.leftControl), .showing(ModifierSet(control: .either))),
        .at(0.2, .keyDown(kVK_Escape), .recorded(ModifierSet(control: .either), kVK_Escape)),
    ]),
    RecordingScenario("a modifier that went down before the recording began still counts, because the key event carries it", [
        .unseen(at: 0, .press(.rightOption)),
        .at(1, .keyDown(kVK_Space), .recorded(ModifierSet(option: .right), kVK_Space)),
    ]),
]

private let modifierChords: [RecordingScenario] = [
    RecordingScenario("Control and Option, Control released first", [
        .at(0, .press(.leftControl), .showing(ModifierSet(control: .either))),
        .at(0.1, .press(.leftOption), .showing(ModifierSet(control: .either, option: .either))),
        .at(0.3, .release(.leftControl), .recorded(ModifierSet(control: .left, option: .left))),
    ]),
    RecordingScenario("Control and Option, Option released first", [
        .at(0, .press(.leftControl), .showing(ModifierSet(control: .either))),
        .at(0.1, .press(.leftOption), .showing(ModifierSet(control: .either, option: .either))),
        .at(0.3, .release(.leftOption), .recorded(ModifierSet(control: .left, option: .left))),
    ]),
    RecordingScenario("a right key and a left key keep their sides", [
        .at(0, .press(.rightControl), .showing(ModifierSet(control: .right))),
        .at(0.1, .press(.leftShift), .showing(ModifierSet(control: .right, shift: .either))),
        .at(2, .release(.leftShift), .recorded(ModifierSet(control: .right, shift: .left))),
    ]),
    RecordingScenario("Fn with Control", [
        .at(0, .press(.function), .showing(fn)),
        .at(0.1, .press(.leftControl), .showing(ModifierSet(control: .either, function: true))),
        .at(0.3, .release(.function), .recorded(ModifierSet(control: .left, function: true))),
    ]),
    RecordingScenario("three modifiers are stored when the first of them comes up", [
        .at(0, .press(.leftControl), .showing(ModifierSet(control: .either))),
        .at(0.1, .press(.leftOption), .showing(ModifierSet(control: .either, option: .either))),
        .at(0.2, .press(.leftCommand), .showing(ModifierSet(control: .either, option: .either, command: .either))),
        .at(0.4, .release(.leftOption), .recorded(ModifierSet(control: .left, option: .left, command: .left))),
    ]),
]

private let singlePresses: [RecordingScenario] = [
    RecordingScenario("Fn alone is stored 0.4 s after its release", [
        .at(0, .press(.function), .showing(fn)),
        .at(1, .release(.function), .showing(fn)),
        .at(1.2, .advance, .showing(fn)),
        .at(1.39, .advance, .showing(fn)),
        .at(1.4, .advance, .recorded(fn)),
    ]),
    RecordingScenario("the wait ends exactly at the interval", recording: ShortcutRecording(action: .dictate, doubleTapInterval: 0.5), [
        .at(0.75, .press(.function), .showing(fn)),
        .at(1, .release(.function), .showing(fn)),
        .at(1.25, .advance, .showing(fn)),
        .at(1.5, .advance, .recorded(fn)),
    ]),
    RecordingScenario("Fn held for a long time and released is still one press", [
        .at(0, .press(.function), .showing(fn)),
        .at(5, .release(.function), .showing(fn)),
        .at(5.5, .advance, .recorded(fn)),
    ]),
    RecordingScenario("the right Command alone keeps its side", [
        .at(0, .press(.rightCommand), .showing(ModifierSet(command: .right))),
        .at(0.1, .release(.rightCommand), .showing(ModifierSet(command: .right))),
        .at(0.6, .advance, .recorded(ModifierSet(command: .right))),
    ]),
    RecordingScenario("the left Option alone keeps its side", [
        .at(0, .press(.leftOption), .showing(ModifierSet(option: .either))),
        .at(0.1, .release(.leftOption), .showing(ModifierSet(option: .left))),
        .at(0.6, .advance, .recorded(ModifierSet(option: .left))),
    ]),
    RecordingScenario("a modifier whose flags name no side is stored for either side", [
        .at(0, .post(.leftOption, flags: .maskAlternate), .showing(ModifierSet(option: .either))),
        .at(0.1, .post(.leftOption, flags: []), .showing(ModifierSet(option: .either))),
        .at(0.6, .advance, .recorded(ModifierSet(option: .either))),
    ]),
    RecordingScenario("F13 alone", [
        .at(0, .keyDown(kVK_F13), .showing(ModifierSet(), kVK_F13)),
        .at(0.1, .keyUp(kVK_F13), .showing(ModifierSet(), kVK_F13)),
        .at(0.6, .advance, .recorded(ModifierSet(), kVK_F13)),
    ]),
    RecordingScenario("F13 pressed while Fn is down is F13 alone", [
        .at(0, .press(.function), .showing(fn)),
        .at(0.1, .keyDown(kVK_F13), .showing(ModifierSet(), kVK_F13)),
        .at(0.2, .keyUp(kVK_F13), .showing(ModifierSet(), kVK_F13)),
        .at(0.3, .release(.function), .showing(ModifierSet(), kVK_F13)),
        .at(0.7, .advance, .recorded(ModifierSet(), kVK_F13)),
    ]),
    RecordingScenario("a keypad key alone", [
        .at(0, .keyDown(kVK_ANSI_Keypad5), .showing(ModifierSet(), kVK_ANSI_Keypad5)),
        .at(0.1, .keyUp(kVK_ANSI_Keypad5), .showing(ModifierSet(), kVK_ANSI_Keypad5)),
        .at(0.6, .advance, .recorded(ModifierSet(), kVK_ANSI_Keypad5)),
    ]),
    RecordingScenario("Home alone", [
        .at(0, .keyDown(kVK_Home), .showing(ModifierSet(), kVK_Home)),
        .at(0.1, .keyUp(kVK_Home), .showing(ModifierSet(), kVK_Home)),
        .at(0.6, .advance, .recorded(ModifierSet(), kVK_Home)),
    ]),
    RecordingScenario("a held key that repeats is one press", [
        .at(0, .keyDown(kVK_F13), .showing(ModifierSet(), kVK_F13)),
        .at(0.5, .keyRepeat(kVK_F13), .showing(ModifierSet(), kVK_F13)),
        .at(0.58, .keyRepeat(kVK_F13), .showing(ModifierSet(), kVK_F13)),
        .at(0.66, .keyRepeat(kVK_F13), .showing(ModifierSet(), kVK_F13)),
        .at(0.7, .keyUp(kVK_F13), .showing(ModifierSet(), kVK_F13)),
        .at(1.2, .advance, .recorded(ModifierSet(), kVK_F13)),
    ]),
    RecordingScenario("a key that was down before the recording began does not record itself by repeating", [
        .unseen(at: 0, .keyDown(kVK_F13)),
        .at(1, .keyRepeat(kVK_F13), .waiting),
        .at(1.08, .keyRepeat(kVK_F13), .waiting),
        .at(1.2, .keyUp(kVK_F13), .waiting),
        .at(2, .advance, .waiting),
    ]),
    RecordingScenario("a second press that comes too late leaves the first one a single press, with no timer", [
        .at(0, .press(.function), .showing(fn)),
        .at(0.1, .release(.function), .showing(fn)),
        .at(0.6, .press(.function), .recorded(fn)),
    ]),
    RecordingScenario("a second press of a key that comes too late leaves the first one a single press", [
        .at(0, .keyDown(kVK_F13), .showing(ModifierSet(), kVK_F13)),
        .at(0.1, .keyUp(kVK_F13), .showing(ModifierSet(), kVK_F13)),
        .at(0.6, .keyDown(kVK_F13), .recorded(ModifierSet(), kVK_F13)),
    ]),
    RecordingScenario("a key pressed while a lone modifier waits for its second press ends the wait", [
        .at(0, .press(.function), .showing(fn)),
        .at(0.1, .release(.function), .showing(fn)),
        .at(0.3, .keyDown(kVK_Space), .recorded(fn)),
    ]),
    RecordingScenario("another modifier pressed while a lone modifier waits for its second press ends the wait", [
        .at(0, .press(.leftCommand), .showing(ModifierSet(command: .either))),
        .at(0.1, .release(.leftCommand), .showing(ModifierSet(command: .left))),
        .at(0.3, .press(.rightCommand), .recorded(ModifierSet(command: .left))),
    ]),
    RecordingScenario("another key pressed while a key waits for its second press ends the wait", [
        .at(0, .keyDown(kVK_F13), .showing(ModifierSet(), kVK_F13)),
        .at(0.1, .keyUp(kVK_F13), .showing(ModifierSet(), kVK_F13)),
        .at(0.3, .keyDown(kVK_F14), .recorded(ModifierSet(), kVK_F13)),
    ]),
    RecordingScenario("a second press just after the interval is too late", recording: ShortcutRecording(action: .dictate, doubleTapInterval: 0.5), [
        .at(0.75, .press(.function), .showing(fn)),
        .at(1, .release(.function), .showing(fn)),
        .at(1.625, .press(.function), .recorded(fn)),
    ]),
    RecordingScenario("a modifier that went down before the recording began is nothing when it comes up", [
        .unseen(at: 0, .press(.leftOption)),
        .at(1, .release(.leftOption), .waiting),
        .at(2, .advance, .waiting),
    ]),
    RecordingScenario("Fn that went down before the recording began is not part of a chord", [
        .unseen(at: 0, .press(.function)),
        .at(1, .keyDown(kVK_Space), .showing(ModifierSet(), kVK_Space)),
    ]),
]

private let doubleTaps: [RecordingScenario] = [
    RecordingScenario("Fn twice", [
        .at(0, .press(.function), .showing(fn)),
        .at(0.1, .release(.function), .showing(fn)),
        .at(0.3, .press(.function), .recordedTwice(.function)),
    ]),
    RecordingScenario("the right Command twice keeps its side", [
        .at(0, .press(.rightCommand), .showing(ModifierSet(command: .right))),
        .at(0.1, .release(.rightCommand), .showing(ModifierSet(command: .right))),
        .at(0.3, .press(.rightCommand), .recordedTwice(.modifier(.command, .right))),
    ]),
    RecordingScenario("the left Shift twice keeps its side", [
        .at(0, .press(.leftShift), .showing(ModifierSet(shift: .either))),
        .at(0.1, .release(.leftShift), .showing(ModifierSet(shift: .left))),
        .at(0.3, .press(.leftShift), .recordedTwice(.modifier(.shift, .left))),
    ]),
    RecordingScenario("a letter twice", [
        .at(0, .keyDown(kVK_ANSI_A), .showing(ModifierSet(), kVK_ANSI_A)),
        .at(0.1, .keyUp(kVK_ANSI_A), .showing(ModifierSet(), kVK_ANSI_A)),
        .at(0.3, .keyDown(kVK_ANSI_A), .recordedTwice(kVK_ANSI_A)),
    ]),
    RecordingScenario("F13 twice", [
        .at(0, .keyDown(kVK_F13), .showing(ModifierSet(), kVK_F13)),
        .at(0.1, .keyUp(kVK_F13), .showing(ModifierSet(), kVK_F13)),
        .at(0.3, .keyDown(kVK_F13), .recordedTwice(kVK_F13)),
    ]),
    RecordingScenario("the interval runs from the first release", [
        .at(0, .press(.function), .showing(fn)),
        .at(2, .release(.function), .showing(fn)),
        .at(2.3, .press(.function), .recordedTwice(.function)),
    ]),
    RecordingScenario("a second press exactly at the interval counts", recording: ShortcutRecording(action: .dictate, doubleTapInterval: 0.5), [
        .at(0.75, .press(.function), .showing(fn)),
        .at(1, .release(.function), .showing(fn)),
        .at(1.5, .press(.function), .recordedTwice(.function)),
    ]),
    RecordingScenario("a second press of a key exactly at the interval counts", recording: ShortcutRecording(action: .dictate, doubleTapInterval: 0.5), [
        .at(0.75, .keyDown(kVK_ANSI_A), .showing(ModifierSet(), kVK_ANSI_A)),
        .at(1, .keyUp(kVK_ANSI_A), .showing(ModifierSet(), kVK_ANSI_A)),
        .at(1.5, .keyDown(kVK_ANSI_A), .recordedTwice(kVK_ANSI_A)),
    ]),
    RecordingScenario("the repeats of a held first press are not the second press", [
        .at(0, .keyDown(kVK_ANSI_A), .showing(ModifierSet(), kVK_ANSI_A)),
        .at(0.5, .keyRepeat(kVK_ANSI_A), .showing(ModifierSet(), kVK_ANSI_A)),
        .at(0.58, .keyRepeat(kVK_ANSI_A), .showing(ModifierSet(), kVK_ANSI_A)),
        .at(0.6, .keyUp(kVK_ANSI_A), .showing(ModifierSet(), kVK_ANSI_A)),
        .at(0.8, .keyDown(kVK_ANSI_A), .recordedTwice(kVK_ANSI_A)),
    ]),
    RecordingScenario("a letter pressed too late starts over, and its next quick press is the double-tap", [
        .at(0, .keyDown(kVK_ANSI_A), .showing(ModifierSet(), kVK_ANSI_A)),
        .at(0.1, .keyUp(kVK_ANSI_A), .showing(ModifierSet(), kVK_ANSI_A)),
        .at(0.6, .keyDown(kVK_ANSI_A), .showing(ModifierSet(), kVK_ANSI_A)),
        .at(0.7, .keyUp(kVK_ANSI_A), .showing(ModifierSet(), kVK_ANSI_A)),
        .at(0.9, .keyDown(kVK_ANSI_A), .recordedTwice(kVK_ANSI_A)),
    ]),
]

private let refusals: [RecordingScenario] = [
    RecordingScenario("Shift with Escape is refused like Shift with any typing key, and the recording stays open", [
        .at(0, .press(.leftShift), .showing(ModifierSet(shift: .either))),
        .at(0.1, .keyDown(kVK_Escape), .hint),
        .at(0.2, .keyUp(kVK_Escape), .hint),
        .at(0.3, .release(.leftShift), .hint),
        .at(1, .advance, .hint),
    ]),
    RecordingScenario("a letter pressed once shows the hint after the wait, and the recording stays open", [
        .at(0, .keyDown(kVK_ANSI_A), .showing(ModifierSet(), kVK_ANSI_A)),
        .at(0.1, .keyUp(kVK_ANSI_A), .showing(ModifierSet(), kVK_ANSI_A)),
        .at(0.4, .advance, .showing(ModifierSet(), kVK_ANSI_A)),
        .at(0.6, .advance, .hint),
        .at(3, .advance, .hint),
        .at(4, .press(.leftOption), .showing(ModifierSet(option: .either))),
        .at(4.2, .keyDown(kVK_ANSI_A), .recorded(ModifierSet(option: .either), kVK_ANSI_A)),
    ]),
    RecordingScenario("Space pressed once", [
        .at(0, .keyDown(kVK_Space), .showing(ModifierSet(), kVK_Space)),
        .at(0.1, .keyUp(kVK_Space), .showing(ModifierSet(), kVK_Space)),
        .at(0.6, .advance, .hint),
    ]),
    RecordingScenario("Delete and an arrow pressed once each", [
        .at(0.6, .keyDown(kVK_Delete), .showing(ModifierSet(), kVK_Delete)),
        .at(0.7, .keyUp(kVK_Delete), .showing(ModifierSet(), kVK_Delete)),
        .at(1.2, .advance, .hint),
        .at(2, .keyDown(kVK_LeftArrow), .showing(ModifierSet(), kVK_LeftArrow)),
        .at(2.1, .keyUp(kVK_LeftArrow), .showing(ModifierSet(), kVK_LeftArrow)),
        .at(2.6, .advance, .hint),
    ]),
    RecordingScenario("an arrow pressed while Fn is down is the arrow alone", [
        .at(0, .press(.function), .showing(fn)),
        .at(0.1, .keyDown(kVK_LeftArrow), .showing(ModifierSet(), kVK_LeftArrow)),
        .at(0.2, .keyUp(kVK_LeftArrow), .showing(ModifierSet(), kVK_LeftArrow)),
        .at(0.3, .release(.function), .showing(ModifierSet(), kVK_LeftArrow)),
        .at(0.7, .advance, .hint),
    ]),
    RecordingScenario("a letter held until it repeats is still one press", [
        .at(0, .keyDown(kVK_ANSI_A), .showing(ModifierSet(), kVK_ANSI_A)),
        .at(0.5, .keyRepeat(kVK_ANSI_A), .showing(ModifierSet(), kVK_ANSI_A)),
        .at(0.58, .keyRepeat(kVK_ANSI_A), .showing(ModifierSet(), kVK_ANSI_A)),
        .at(0.6, .keyUp(kVK_ANSI_A), .showing(ModifierSet(), kVK_ANSI_A)),
        .at(1.1, .advance, .hint),
    ]),
    RecordingScenario("Shift with a letter shows the hint at once, and releasing Shift stores nothing", [
        .at(0, .press(.leftShift), .showing(ModifierSet(shift: .either))),
        .at(0.2, .keyDown(kVK_ANSI_A), .hint),
        .at(0.3, .keyUp(kVK_ANSI_A), .hint),
        .at(0.4, .release(.leftShift), .hint),
        .at(2, .advance, .hint),
    ]),
    RecordingScenario("the hint goes away at the next press", [
        .at(0, .keyDown(kVK_ANSI_A), .showing(ModifierSet(), kVK_ANSI_A)),
        .at(0.1, .keyUp(kVK_ANSI_A), .showing(ModifierSet(), kVK_ANSI_A)),
        .at(0.6, .advance, .hint),
        .at(1, .press(.function), .showing(fn)),
        .at(1.1, .release(.function), .showing(fn)),
        .at(1.6, .advance, .recorded(fn)),
    ]),
    RecordingScenario("a modifier pressed while a letter waits for its second press refuses the letter and starts a chord", [
        .at(0, .keyDown(kVK_ANSI_A), .showing(ModifierSet(), kVK_ANSI_A)),
        .at(0.1, .keyUp(kVK_ANSI_A), .showing(ModifierSet(), kVK_ANSI_A)),
        .at(0.3, .press(.leftOption), .showing(ModifierSet(option: .either), refusal: .needsModifier)),
        .at(0.5, .keyDown(kVK_Space), .recorded(ModifierSet(option: .either), kVK_Space)),
    ]),
    RecordingScenario("both keys of one modifier pressed alone are refused, because one tap of either key would start dictation", [
        .at(0, .press(.leftCommand), .showing(ModifierSet(command: .either))),
        .at(0.1, .press(.rightCommand), .showing(ModifierSet(command: .either))),
        .at(0.3, .release(.leftCommand), .refused(.bothSides)),
        .at(0.4, .release(.rightCommand), .refused(.bothSides)),
        .at(2, .advance, .refused(.bothSides)),
    ]),
    RecordingScenario("both keys of one modifier in a chord of modifiers are refused", [
        .at(0, .press(.leftControl), .showing(ModifierSet(control: .either))),
        .at(0.1, .press(.leftOption), .showing(ModifierSet(control: .either, option: .either))),
        .at(0.2, .press(.rightOption), .showing(ModifierSet(control: .either, option: .either))),
        .at(0.4, .release(.leftControl), .refused(.bothSides)),
    ]),
    RecordingScenario("after both keys of one modifier, one key alone records", [
        .at(0, .press(.leftShift), .showing(ModifierSet(shift: .either))),
        .at(0.1, .press(.rightShift), .showing(ModifierSet(shift: .either))),
        .at(0.2, .release(.rightShift), .refused(.bothSides)),
        .at(0.3, .release(.leftShift), .refused(.bothSides)),
        .at(1, .press(.rightShift), .showing(ModifierSet(shift: .right))),
        .at(1.1, .release(.rightShift), .showing(ModifierSet(shift: .right))),
        .at(1.6, .advance, .recorded(ModifierSet(shift: .right))),
    ]),
    RecordingScenario("a modifier pressed while a letter is down refuses the letter at once and belongs to no shortcut", [
        .at(0, .keyDown(kVK_ANSI_A), .showing(ModifierSet(), kVK_ANSI_A)),
        .at(0.1, .press(.leftOption), .hint),
        .at(0.2, .release(.leftOption), .hint),
        .at(0.3, .keyUp(kVK_ANSI_A), .hint),
        .at(0.8, .advance, .hint),
    ]),
]

private let refusalsThatLast: [RecordingScenario] = [
    RecordingScenario("a media key with Option held, then Shift pressed and released, stores nothing", [
        .at(0, .press(.leftOption), .showing(ModifierSet(option: .either))),
        .at(0.1, .mediaKey, .refused(.keyTaken)),
        .at(0.2, .press(.leftShift), .refused(.keyTaken)),
        .at(0.3, .release(.leftShift), .refused(.keyTaken)),
        .at(1, .advance, .refused(.keyTaken)),
        .at(1.1, .release(.leftOption), .refused(.keyTaken)),
        .at(2, .advance, .refused(.keyTaken)),
    ]),
    RecordingScenario("once every modifier is up, the next press records", [
        .at(0, .press(.leftOption), .showing(ModifierSet(option: .either))),
        .at(0.1, .mediaKey, .refused(.keyTaken)),
        .at(0.2, .release(.leftOption), .refused(.keyTaken)),
        .at(1, .press(.rightCommand), .showing(ModifierSet(command: .right))),
        .at(1.1, .release(.rightCommand), .showing(ModifierSet(command: .right))),
        .at(1.6, .advance, .recorded(ModifierSet(command: .right))),
    ]),
    RecordingScenario("Shift with a letter, then Option pressed and released while Shift is held, stores nothing", [
        .at(0, .press(.leftShift), .showing(ModifierSet(shift: .either))),
        .at(0.1, .keyDown(kVK_ANSI_A), .hint),
        .at(0.2, .keyUp(kVK_ANSI_A), .hint),
        .at(0.3, .press(.leftOption), .hint),
        .at(0.4, .release(.leftOption), .hint),
        .at(0.5, .release(.leftShift), .hint),
        .at(2, .advance, .hint),
    ]),
    RecordingScenario("after both keys of one modifier, another modifier pressed before both are up stores nothing", [
        .at(0, .press(.leftCommand), .showing(ModifierSet(command: .either))),
        .at(0.1, .press(.rightCommand), .showing(ModifierSet(command: .either))),
        .at(0.2, .release(.leftCommand), .refused(.bothSides)),
        .at(0.3, .press(.leftOption), .refused(.bothSides)),
        .at(0.4, .release(.leftOption), .refused(.bothSides)),
        .at(0.5, .release(.rightCommand), .refused(.bothSides)),
        .at(2, .advance, .refused(.bothSides)),
    ]),
    RecordingScenario("a key pressed while a refusal lasts records a chord with that key", [
        .at(0, .press(.leftOption), .showing(ModifierSet(option: .either))),
        .at(0.1, .mediaKey, .refused(.keyTaken)),
        .at(0.2, .press(.leftShift), .refused(.keyTaken)),
        .at(0.3, .keyDown(kVK_Space), .recorded(ModifierSet(option: .either, shift: .either), kVK_Space)),
    ]),
]

private let doubleTapsRuledOut: [RecordingScenario] = [
    RecordingScenario("Space, Shift pressed while Space is down, and Space again is no double-tap", [
        .at(0, .keyDown(kVK_Space), .showing(ModifierSet(), kVK_Space)),
        .at(0.05, .press(.leftShift), .hint),
        .at(0.1, .keyUp(kVK_Space), .hint),
        .at(0.15, .release(.leftShift), .hint),
        .at(0.2, .keyDown(kVK_Space), .showing(ModifierSet(), kVK_Space)),
        .at(0.25, .keyUp(kVK_Space), .showing(ModifierSet(), kVK_Space)),
        .at(0.7, .advance, .hint),
    ]),
    RecordingScenario("F13 with a modifier pressed while it is down is F13 alone, stored at once", [
        .at(0, .keyDown(kVK_F13), .showing(ModifierSet(), kVK_F13)),
        .at(0.05, .press(.rightCommand), .recorded(ModifierSet(), kVK_F13)),
    ]),
    RecordingScenario("a repeat of another key while a key waits for its second press stores the first key", [
        .unseen(at: 0, .keyDown(kVK_ANSI_A)),
        .at(1, .keyDown(kVK_F13), .showing(ModifierSet(), kVK_F13)),
        .at(1.1, .keyUp(kVK_F13), .showing(ModifierSet(), kVK_F13)),
        .at(1.15, .keyRepeat(kVK_ANSI_A), .recorded(ModifierSet(), kVK_F13)),
    ]),
    RecordingScenario("a repeat of a key while a lone modifier waits for its second press stores the modifier", [
        .unseen(at: 0, .keyDown(kVK_ANSI_A)),
        .at(1, .press(.function), .showing(fn)),
        .at(1.1, .release(.function), .showing(fn)),
        .at(1.15, .keyRepeat(kVK_ANSI_A), .recorded(fn)),
    ]),
    RecordingScenario("a repeat of a key while a lone modifier is down drops the modifier, so its next press starts over", [
        .unseen(at: 0, .keyDown(kVK_ANSI_A)),
        .at(1, .press(.function), .showing(fn)),
        .at(1.05, .keyRepeat(kVK_ANSI_A), .waiting),
        .at(1.1, .release(.function), .waiting),
        .at(1.2, .press(.function), .showing(fn)),
        .at(1.3, .release(.function), .showing(fn)),
        .at(1.8, .advance, .recorded(fn)),
    ]),
]

private let keysTaken: [RecordingScenario] = [
    RecordingScenario("Option held while another app's hot key takes Space", [
        .at(0, .press(.leftOption), .showing(ModifierSet(option: .either))),
        .unseen(at: 0.1, .keyDown(kVK_Space)),
        .unseen(at: 0.2, .keyUp(kVK_Space)),
        .at(0.3, .release(.leftOption), .refused(.keyTaken)),
        .at(1, .advance, .refused(.keyTaken)),
    ]),
    RecordingScenario("a key that macOS takes while a lone modifier waits for its second press", [
        .at(0, .press(.function), .showing(fn)),
        .at(0.1, .release(.function), .showing(fn)),
        .unseen(at: 0.2, .keyDown(kVK_F5)),
        .at(0.5, .advance, .refused(.keyTaken)),
    ]),
    RecordingScenario("a key taken during a press that the recorder then sees ends only the attempt before it", [
        .at(0, .press(.leftControl), .showing(ModifierSet(control: .either))),
        .unseen(at: 0.1, .keyDown(kVK_ANSI_X)),
        .at(0.2, .keyDown(kVK_ANSI_C), .recorded(ModifierSet(control: .either), kVK_ANSI_C)),
    ]),
    RecordingScenario("a key-down that an app posts does not hide a later one that is taken", [
        .at(0, .press(.leftShift), .showing(ModifierSet(shift: .either))),
        .at(0.1, .postKeyDown(kVK_ANSI_A), .hint),
        .at(0.2, .release(.leftShift), .hint),
        .at(0.3, .press(.leftOption), .showing(ModifierSet(option: .either))),
        .unseen(at: 0.4, .keyDown(kVK_Space)),
        .at(0.5, .release(.leftOption), .refused(.keyTaken)),
    ]),
    RecordingScenario("a media key pressed with a modifier", [
        .at(0, .press(.leftOption), .showing(ModifierSet(option: .either))),
        .at(0.1, .mediaKey, .refused(.keyTaken)),
        .at(0.2, .release(.leftOption), .refused(.keyTaken)),
        .at(1, .advance, .refused(.keyTaken)),
    ]),
    RecordingScenario("a media key while a key waits for its second press", [
        .at(0, .keyDown(kVK_F13), .showing(ModifierSet(), kVK_F13)),
        .at(0.1, .keyUp(kVK_F13), .showing(ModifierSet(), kVK_F13)),
        .at(0.2, .mediaKey, .refused(.keyTaken)),
        .at(1, .advance, .refused(.keyTaken)),
    ]),
    RecordingScenario("after a taken key the next press records", [
        .at(0, .press(.leftOption), .showing(ModifierSet(option: .either))),
        .unseen(at: 0.1, .keyDown(kVK_Space)),
        .at(0.3, .release(.leftOption), .refused(.keyTaken)),
        .at(1, .press(.rightCommand), .showing(ModifierSet(command: .right))),
        .at(1.1, .release(.rightCommand), .showing(ModifierSet(command: .right))),
        .at(1.6, .advance, .recorded(ModifierSet(command: .right))),
    ]),
]

private let endings: [RecordingScenario] = [
    RecordingScenario("Escape as the first key", [
        .at(0, .keyDown(kVK_Escape), .cancelled),
    ]),
    RecordingScenario("Escape while a single press waits for its second press drops that press", [
        .at(0, .press(.function), .showing(fn)),
        .at(0.1, .release(.function), .showing(fn)),
        .at(0.3, .keyDown(kVK_Escape), .cancelled),
        .at(2, .advance, .cancelled),
    ]),
    RecordingScenario("Escape after the hint", [
        .at(0, .keyDown(kVK_ANSI_A), .showing(ModifierSet(), kVK_ANSI_A)),
        .at(0.1, .keyUp(kVK_ANSI_A), .showing(ModifierSet(), kVK_ANSI_A)),
        .at(0.6, .advance, .hint),
        .at(1, .keyDown(kVK_Escape), .cancelled),
    ]),
    RecordingScenario("Tab as the first key moves focus on, so it is no double-tap", [
        .at(0, .keyDown(kVK_Tab), .tabbedAway),
        .at(0.1, .keyUp(kVK_Tab), .tabbedAway),
        .at(0.2, .keyDown(kVK_Tab), .tabbedAway),
    ]),
    RecordingScenario("Shift-Tab moves focus back", [
        .at(0, .press(.rightShift), .showing(ModifierSet(shift: .right))),
        .at(0.1, .keyDown(kVK_Tab), .tabbedAway),
    ]),
    RecordingScenario("Tab while a single press waits for its second press drops that press", [
        .at(0, .press(.function), .showing(fn)),
        .at(0.1, .release(.function), .showing(fn)),
        .at(0.2, .keyDown(kVK_Tab), .tabbedAway),
        .at(2, .advance, .tabbedAway),
    ]),
    RecordingScenario("Tab with a modifier other than Shift is a chord", [
        .at(0, .press(.leftControl), .showing(ModifierSet(control: .either))),
        .at(0.1, .keyDown(kVK_Tab), .recorded(ModifierSet(control: .either), kVK_Tab)),
    ]),
]
