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

    @Test(arguments: keysTakenOutsideAShortcutWithoutAKey)
    func `a key that went down without reaching the recorder changes nothing unless the shortcut has no key`(scenario: RecordingScenario) {
        scenario.run()
    }

    @Test(arguments: keyStateBehind)
    func `a key state that shows a change after its event changes nothing`(scenario: RecordingScenario) {
        scenario.run()
    }

    @Test(arguments: refusalsThatLast)
    func `after a refusal while a modifier is held, no shortcut without a key begins until every modifier is up`(scenario: RecordingScenario) {
        scenario.run()
    }

    @Test(arguments: [keyedChords, modifierChords, singlePresses, doubleTaps, doubleTapsRuledOut, refusals, refusalsThatLast, endings].joined())
    func `a keyboard on which no key is ever down changes nothing`(scenario: RecordingScenario) {
        scenario.run(readsKeyState: false)
    }

    @Test(arguments: endings)
    func `Escape alone cancels, and Tab alone moves focus on without storing`(scenario: RecordingScenario) {
        scenario.run()
    }

    @Test
    func `the deadline is the end of the wait for a second press, and there is none otherwise`() {
        var keyboard = ShortcutKeyboard()
        var recording = ShortcutRecording(action: .dictate, keysDown: [], doubleTapInterval: 0.5)
        #expect(recording.nextDeadline == nil)

        recording.handle(keyboard.press(.function, at: 1), keysDown: [])
        #expect(recording.nextDeadline == nil)
        recording.handle(keyboard.release(.function, at: 1.25), keysDown: [])
        #expect(recording.nextDeadline == 1.75)

        recording.advance(to: 1.75, keysDown: [])
        #expect(recording.status == .recorded(ModifierSet(function: true)))
        #expect(recording.nextDeadline == nil)
    }

    @Test
    func `nothing changes a recording that has ended`() {
        var keyboard = ShortcutKeyboard()
        var recording = ShortcutRecording(action: .dictate, keysDown: [])
        recording.handle(keyboard.press(.leftOption, at: 0), keysDown: keyboard.keysDown)
        recording.handle(keyboard.press(KeyCode(rawValue: UInt16(kVK_Space))!, at: 0.1), keysDown: keyboard.keysDown)
        let ended = recording

        recording.handle(keyboard.release(KeyCode(rawValue: UInt16(kVK_Space))!, at: 0.2), keysDown: keyboard.keysDown)
        recording.handle(keyboard.release(.leftOption, at: 0.3), keysDown: keyboard.keysDown)
        recording.observe(keysDown: [KeyCode(rawValue: UInt16(kVK_ANSI_X))!])
        recording.handle(keyboard.press(.function, at: 0.4), keysDown: [])
        recording.handle(keyboard.release(.function, at: 0.5), keysDown: [])
        recording.advance(to: 5, keysDown: [])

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
    RecordingScenario("the wait ends exactly at the interval", doubleTapInterval: 0.5, [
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
    RecordingScenario("a second press just after the interval is too late", doubleTapInterval: 0.5, [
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
    RecordingScenario("a second press exactly at the interval counts", doubleTapInterval: 0.5, [
        .at(0.75, .press(.function), .showing(fn)),
        .at(1, .release(.function), .showing(fn)),
        .at(1.5, .press(.function), .recordedTwice(.function)),
    ]),
    RecordingScenario("a second press of a key exactly at the interval counts", doubleTapInterval: 0.5, [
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
    RecordingScenario("a key whose key-down another app takes and whose key-up arrives refuses Option when it comes up", [
        .at(0, .press(.leftOption), .showing(ModifierSet(option: .either))),
        .unseen(at: 0.1, .keyDown(kVK_Space)),
        .at(0.11, .poll, .showing(ModifierSet(option: .either))),
        .at(0.2, .keyUp(kVK_Space), .refused(.keyTaken)),
        .at(0.3, .release(.leftOption), .refused(.keyTaken)),
        .at(1, .advance, .refused(.keyTaken)),
    ]),
    RecordingScenario("Option held while another app's hot key takes Space, Space released first", [
        .at(0, .press(.leftOption), .showing(ModifierSet(option: .either))),
        .unseen(at: 0.1, .keyDown(kVK_Space)),
        .at(0.11, .poll, .showing(ModifierSet(option: .either))),
        .unseen(at: 0.2, .keyUp(kVK_Space)),
        .at(0.21, .poll, .refused(.keyTaken)),
        .at(0.3, .release(.leftOption), .refused(.keyTaken)),
        .at(1, .advance, .refused(.keyTaken)),
    ]),
    RecordingScenario("Option held while another app's hot key takes Space, Option released first", [
        .at(0, .press(.leftOption), .showing(ModifierSet(option: .either))),
        .unseen(at: 0.1, .keyDown(kVK_Space)),
        .at(0.11, .poll, .showing(ModifierSet(option: .either))),
        .at(0.2, .release(.leftOption), .showing(ModifierSet(option: .left))),
        .unseen(at: 0.3, .keyUp(kVK_Space)),
        .at(0.31, .poll, .refused(.keyTaken)),
        .at(1, .advance, .refused(.keyTaken)),
    ]),
    RecordingScenario("Option held while another app's hot key takes Space, Space still down when the wait ends", [
        .at(0, .press(.leftOption), .showing(ModifierSet(option: .either))),
        .unseen(at: 0.1, .keyDown(kVK_Space)),
        .at(0.2, .release(.leftOption), .showing(ModifierSet(option: .left))),
        .at(0.7, .advance, .refused(.keyTaken)),
        .unseen(at: 0.8, .keyUp(kVK_Space)),
        .at(1, .advance, .refused(.keyTaken)),
    ]),
    RecordingScenario("Control and Option held while another app's hot key takes Space, seen first at the release", [
        .at(0, .press(.leftControl), .showing(ModifierSet(control: .either))),
        .at(0.1, .press(.leftOption), .showing(ModifierSet(control: .either, option: .either))),
        .unseen(at: 0.2, .keyDown(kVK_Space)),
        .at(0.3, .release(.leftOption), .refused(.keyTaken)),
        .at(0.4, .release(.leftControl), .refused(.keyTaken)),
        .unseen(at: 0.5, .keyUp(kVK_Space)),
        .at(1, .advance, .refused(.keyTaken)),
    ]),
    RecordingScenario("Control and Option held while another app's hot key takes Space, Space released first", [
        .at(0, .press(.leftControl), .showing(ModifierSet(control: .either))),
        .at(0.1, .press(.leftOption), .showing(ModifierSet(control: .either, option: .either))),
        .unseen(at: 0.2, .keyDown(kVK_Space)),
        .at(0.21, .poll, .showing(ModifierSet(control: .either, option: .either))),
        .unseen(at: 0.3, .keyUp(kVK_Space)),
        .at(0.31, .poll, .refused(.keyTaken)),
        .at(0.4, .release(.leftOption), .refused(.keyTaken)),
        .at(0.5, .release(.leftControl), .refused(.keyTaken)),
        .at(1, .advance, .refused(.keyTaken)),
    ]),
    RecordingScenario("a key that macOS takes while a lone modifier waits for its second press", [
        .at(0, .press(.function), .showing(fn)),
        .at(0.1, .release(.function), .showing(fn)),
        .unseen(at: 0.2, .keyDown(kVK_F5)),
        .at(0.5, .advance, .refused(.keyTaken)),
    ]),
    RecordingScenario("a key taken between the two presses of Fn and still down at the second is no double-tap", [
        .at(0, .press(.function), .showing(fn)),
        .at(0.1, .release(.function), .showing(fn)),
        .unseen(at: 0.15, .keyDown(kVK_F5)),
        .at(0.25, .press(.function), .refused(.keyTaken)),
        .at(0.3, .release(.function), .refused(.keyTaken)),
        .unseen(at: 0.35, .keyUp(kVK_F5)),
        .at(1, .advance, .refused(.keyTaken)),
    ]),
    RecordingScenario("a key taken and released between the two presses of Fn refuses the first, and the second starts over", [
        .at(0, .press(.function), .showing(fn)),
        .at(0.1, .release(.function), .showing(fn)),
        .unseen(at: 0.15, .keyDown(kVK_F5)),
        .at(0.16, .poll, .showing(fn)),
        .unseen(at: 0.2, .keyUp(kVK_F5)),
        .at(0.21, .poll, .refused(.keyTaken)),
        .at(0.3, .press(.function), .showing(fn)),
        .at(0.35, .release(.function), .showing(fn)),
        .at(0.75, .advance, .recorded(fn)),
    ]),
    RecordingScenario("a key that another app takes while a lone Fn waits refuses Fn when the key's repeat arrives", [
        .at(0, .press(.function), .showing(fn)),
        .at(0.1, .release(.function), .showing(fn)),
        .unseen(at: 0.11, .keyDown(kVK_F5)),
        .at(0.12, .poll, .showing(fn)),
        .at(0.36, .keyRepeat(kVK_F5), .refused(.keyTaken)),
        .unseen(at: 0.4, .keyUp(kVK_F5)),
        .at(1, .advance, .refused(.keyTaken)),
    ]),
    RecordingScenario("a key taken while Control is held does not stop a chord with a key that arrives", [
        .at(0, .press(.leftControl), .showing(ModifierSet(control: .either))),
        .unseen(at: 0.1, .keyDown(kVK_ANSI_X)),
        .at(0.2, .keyDown(kVK_ANSI_C), .recorded(ModifierSet(control: .either), kVK_ANSI_C)),
    ]),
    RecordingScenario("a key held since before the recording began, then Fn alone", [
        .unseen(at: 0, .keyDown(kVK_ANSI_A)),
        .at(1, .press(.function), .showing(fn)),
        .at(1.1, .release(.function), .showing(fn)),
        .at(1.2, .keyUp(kVK_ANSI_A), .showing(fn)),
        .at(1.5, .advance, .recorded(fn)),
    ]),
    RecordingScenario("a key held since before the recording began and still down, then Fn alone", [
        .unseen(at: 0, .keyDown(kVK_F13)),
        .at(1, .keyRepeat(kVK_F13), .waiting),
        .at(1.1, .press(.function), .showing(fn)),
        .at(1.2, .release(.function), .showing(fn)),
        .at(1.6, .advance, .recorded(fn)),
    ]),
    RecordingScenario("F13 seen on the keyboard before its key-down arrives is F13 alone", [
        .at(0, .poll, .waiting),
        .unseen(at: 0.1, .keyDown(kVK_F13)),
        .at(0.102, .poll, .waiting),
        .at(0.105, .postKeyDown(kVK_F13), .showing(ModifierSet(), kVK_F13)),
        .unseen(at: 0.2, .keyUp(kVK_F13)),
        .at(0.202, .poll, .showing(ModifierSet(), kVK_F13)),
        .at(0.205, .postKeyUp(kVK_F13), .showing(ModifierSet(), kVK_F13)),
        .at(0.7, .advance, .recorded(ModifierSet(), kVK_F13)),
    ]),
    RecordingScenario("F13 twice, each press seen on the keyboard before its key-down arrives", [
        .at(0, .poll, .waiting),
        .unseen(at: 0.1, .keyDown(kVK_F13)),
        .at(0.102, .poll, .waiting),
        .at(0.105, .postKeyDown(kVK_F13), .showing(ModifierSet(), kVK_F13)),
        .unseen(at: 0.2, .keyUp(kVK_F13)),
        .at(0.202, .poll, .showing(ModifierSet(), kVK_F13)),
        .at(0.205, .postKeyUp(kVK_F13), .showing(ModifierSet(), kVK_F13)),
        .unseen(at: 0.3, .keyDown(kVK_F13)),
        .at(0.302, .poll, .showing(ModifierSet(), kVK_F13)),
        .at(0.305, .postKeyDown(kVK_F13), .recordedTwice(kVK_F13)),
    ]),
    RecordingScenario("a key-down that arrives after its key is up again is no taken key", [
        .at(0, .poll, .waiting),
        .unseen(at: 0.1, .keyDown(kVK_F13)),
        .at(0.102, .poll, .waiting),
        .unseen(at: 0.2, .keyUp(kVK_F13)),
        .at(0.25, .postKeyDown(kVK_F13), .showing(ModifierSet(), kVK_F13)),
        .at(0.26, .postKeyUp(kVK_F13), .showing(ModifierSet(), kVK_F13)),
        .at(0.7, .advance, .recorded(ModifierSet(), kVK_F13)),
    ]),
    RecordingScenario("a key-down that arrives after its key is up again settles a lone Fn as a key that arrives does", [
        .at(0, .press(.function), .showing(fn)),
        .at(0.1, .release(.function), .showing(fn)),
        .unseen(at: 0.15, .keyDown(kVK_F13)),
        .at(0.152, .poll, .showing(fn)),
        .unseen(at: 0.2, .keyUp(kVK_F13)),
        .at(0.25, .postKeyDown(kVK_F13), .recorded(fn)),
    ]),
    RecordingScenario("a key that an app posts is no taken key, though the keyboard never has it down", [
        .at(0, .press(.leftShift), .showing(ModifierSet(shift: .either))),
        .at(0.1, .postKeyDown(kVK_ANSI_A), .hint),
        .at(0.15, .postKeyUp(kVK_ANSI_A), .hint),
        .at(0.2, .release(.leftShift), .hint),
        .at(0.3, .press(.function), .showing(fn)),
        .at(0.4, .release(.function), .showing(fn)),
        .at(0.8, .advance, .recorded(fn)),
    ]),
    RecordingScenario("a key that an app posts does not hide a later one that is taken", [
        .at(0, .press(.leftShift), .showing(ModifierSet(shift: .either))),
        .at(0.1, .postKeyDown(kVK_ANSI_A), .hint),
        .at(0.2, .release(.leftShift), .hint),
        .at(0.3, .press(.leftOption), .showing(ModifierSet(option: .either))),
        .unseen(at: 0.4, .keyDown(kVK_Space)),
        .at(0.5, .release(.leftOption), .showing(ModifierSet(option: .left))),
        .at(0.9, .advance, .refused(.keyTaken)),
    ]),
    RecordingScenario("a key whose key-up never arrived is taken the next time it goes down", [
        .at(0, .press(.leftShift), .showing(ModifierSet(shift: .either))),
        .at(0.1, .keyDown(kVK_ANSI_A), .hint),
        .unseen(at: 0.2, .keyUp(kVK_ANSI_A)),
        .at(0.3, .release(.leftShift), .hint),
        .at(0.4, .press(.leftOption), .showing(ModifierSet(option: .either))),
        .unseen(at: 0.5, .keyDown(kVK_ANSI_A)),
        .at(0.6, .release(.leftOption), .showing(ModifierSet(option: .left))),
        .at(1, .advance, .refused(.keyTaken)),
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
    RecordingScenario("a key taken while Fn is still held after a repeat dropped its attempt refuses the shortcut that Fn begins", [
        .unseen(at: 0, .keyDown(kVK_ANSI_A)),
        .at(1, .press(.function), .showing(fn)),
        .unseen(at: 1.1, .keyDown(kVK_F5)),
        .at(1.15, .keyRepeat(kVK_ANSI_A), .waiting),
        .unseen(at: 1.2, .keyUp(kVK_F5)),
        .at(1.21, .poll, .refused(.keyTaken)),
        .at(1.3, .press(.leftOption), .refused(.keyTaken)),
        .at(1.4, .release(.function), .refused(.keyTaken)),
        .at(2, .advance, .refused(.keyTaken)),
    ]),
    RecordingScenario("a taken key refuses until every modifier is up, and the next press after that records", [
        .at(0, .press(.leftOption), .showing(ModifierSet(option: .either))),
        .unseen(at: 0.1, .keyDown(kVK_Space)),
        .at(0.11, .poll, .showing(ModifierSet(option: .either))),
        .unseen(at: 0.2, .keyUp(kVK_Space)),
        .at(0.21, .poll, .refused(.keyTaken)),
        .at(0.3, .press(.leftShift), .refused(.keyTaken)),
        .at(0.4, .release(.leftShift), .refused(.keyTaken)),
        .at(1, .advance, .refused(.keyTaken)),
        .at(1.1, .release(.leftOption), .refused(.keyTaken)),
        .at(2, .press(.rightCommand), .showing(ModifierSet(command: .right))),
        .at(2.1, .release(.rightCommand), .showing(ModifierSet(command: .right))),
        .at(2.6, .advance, .recorded(ModifierSet(command: .right))),
    ]),
    RecordingScenario("a key taken after Shift with a letter was refused, while Shift is still held, shows that hint", [
        .at(0, .press(.leftShift), .showing(ModifierSet(shift: .either))),
        .at(0.1, .keyDown(kVK_ANSI_A), .hint),
        .at(0.15, .keyUp(kVK_ANSI_A), .hint),
        .unseen(at: 0.2, .keyDown(kVK_Space)),
        .at(0.21, .poll, .hint),
        .unseen(at: 0.3, .keyUp(kVK_Space)),
        .at(0.31, .poll, .refused(.keyTaken)),
        .at(0.4, .release(.leftShift), .refused(.keyTaken)),
        .at(1, .advance, .refused(.keyTaken)),
    ]),
    RecordingScenario("a key shown down before its key-down arrived, whose key-up never arrived, is seen when another app takes it later", [
        .at(0, .press(.leftShift), .showing(ModifierSet(shift: .either))),
        .unseen(at: 0.1, .keyDown(kVK_ANSI_A)),
        .at(0.102, .poll, .showing(ModifierSet(shift: .either))),
        .at(0.105, .postKeyDown(kVK_ANSI_A), .hint),
        .unseen(at: 0.2, .keyUp(kVK_ANSI_A)),
        .at(0.21, .poll, .hint),
        .at(0.3, .release(.leftShift), .hint),
        .at(0.4, .press(.leftOption), .showing(ModifierSet(option: .either))),
        .unseen(at: 0.5, .keyDown(kVK_ANSI_A)),
        .at(0.51, .poll, .showing(ModifierSet(option: .either))),
        .at(0.6, .release(.leftOption), .showing(ModifierSet(option: .left))),
        .at(1, .advance, .refused(.keyTaken)),
    ]),
]

private let keysTakenOutsideAShortcutWithoutAKey: [RecordingScenario] = [
    RecordingScenario("a key that another app takes while F13 is held with Fn changes nothing", [
        .at(0, .press(.function), .showing(fn)),
        .at(0.1, .keyDown(kVK_F13), .showing(ModifierSet(), kVK_F13)),
        .unseen(at: 0.2, .keyDown(kVK_Space)),
        .at(0.21, .poll, .showing(ModifierSet(), kVK_F13)),
        .unseen(at: 0.3, .keyUp(kVK_Space)),
        .at(0.31, .poll, .showing(ModifierSet(), kVK_F13)),
        .at(0.4, .keyUp(kVK_F13), .showing(ModifierSet(), kVK_F13)),
        .at(0.5, .release(.function), .showing(ModifierSet(), kVK_F13)),
        .at(0.9, .advance, .recorded(ModifierSet(), kVK_F13)),
    ]),
    RecordingScenario("a key that another app takes, pressed alone, shows no hint", [
        .at(0, .poll, .waiting),
        .unseen(at: 0.1, .keyDown(kVK_Space)),
        .at(0.11, .poll, .waiting),
        .unseen(at: 0.2, .keyUp(kVK_Space)),
        .at(0.21, .poll, .waiting),
        .at(1, .advance, .waiting),
    ]),
    RecordingScenario("a key that another app takes while a key is held changes nothing", [
        .at(0, .keyDown(kVK_F13), .showing(ModifierSet(), kVK_F13)),
        .unseen(at: 0.1, .keyDown(kVK_Space)),
        .at(0.11, .poll, .showing(ModifierSet(), kVK_F13)),
        .unseen(at: 0.2, .keyUp(kVK_Space)),
        .at(0.21, .poll, .showing(ModifierSet(), kVK_F13)),
        .at(0.3, .keyUp(kVK_F13), .showing(ModifierSet(), kVK_F13)),
        .at(0.7, .advance, .recorded(ModifierSet(), kVK_F13)),
    ]),
    RecordingScenario("a key that another app takes while a key waits for its second press changes nothing", [
        .at(0, .keyDown(kVK_F13), .showing(ModifierSet(), kVK_F13)),
        .at(0.1, .keyUp(kVK_F13), .showing(ModifierSet(), kVK_F13)),
        .unseen(at: 0.15, .keyDown(kVK_Space)),
        .at(0.16, .poll, .showing(ModifierSet(), kVK_F13)),
        .unseen(at: 0.2, .keyUp(kVK_Space)),
        .at(0.21, .poll, .showing(ModifierSet(), kVK_F13)),
        .at(0.5, .advance, .recorded(ModifierSet(), kVK_F13)),
    ]),
    RecordingScenario("a key that another app remaps, pressed alone, is stored as the key it arrives as", [
        .at(0, .poll, .waiting),
        .unseen(at: 0.1, .keyDown(kVK_F14)),
        .at(0.1, .postKeyDown(kVK_F13), .showing(ModifierSet(), kVK_F13)),
        .at(0.15, .poll, .showing(ModifierSet(), kVK_F13)),
        .unseen(at: 0.2, .keyUp(kVK_F14)),
        .at(0.2, .postKeyUp(kVK_F13), .showing(ModifierSet(), kVK_F13)),
        .at(0.7, .advance, .recorded(ModifierSet(), kVK_F13)),
    ]),
    RecordingScenario("Option with a key that another app remaps is stored with the key it arrives as", [
        .at(0, .press(.leftOption), .showing(ModifierSet(option: .either))),
        .unseen(at: 0.1, .keyDown(kVK_F14)),
        .at(0.1, .postKeyDown(kVK_F13), .recorded(ModifierSet(option: .either), kVK_F13)),
    ]),
]

private let keyStateBehind: [RecordingScenario] = [
    RecordingScenario("F13 alone, with the key state 5 ms behind its events", [
        .at(0, .poll, .waiting),
        .at(0.1, .postKeyDown(kVK_F13), .showing(ModifierSet(), kVK_F13)),
        .unseen(at: 0.105, .keyDown(kVK_F13)),
        .at(0.11, .poll, .showing(ModifierSet(), kVK_F13)),
        .at(0.2, .postKeyUp(kVK_F13), .showing(ModifierSet(), kVK_F13)),
        .unseen(at: 0.205, .keyUp(kVK_F13)),
        .at(0.21, .poll, .showing(ModifierSet(), kVK_F13)),
        .at(0.7, .advance, .recorded(ModifierSet(), kVK_F13)),
    ]),
    RecordingScenario("F13 twice, with the key state 5 ms behind its events", [
        .at(0, .poll, .waiting),
        .at(0.1, .postKeyDown(kVK_F13), .showing(ModifierSet(), kVK_F13)),
        .unseen(at: 0.105, .keyDown(kVK_F13)),
        .at(0.11, .poll, .showing(ModifierSet(), kVK_F13)),
        .at(0.2, .postKeyUp(kVK_F13), .showing(ModifierSet(), kVK_F13)),
        .unseen(at: 0.205, .keyUp(kVK_F13)),
        .at(0.21, .poll, .showing(ModifierSet(), kVK_F13)),
        .at(0.3, .postKeyDown(kVK_F13), .recordedTwice(kVK_F13)),
    ]),
    RecordingScenario("F13 twice, with its events 90 ms late and the key state on time", [
        .at(0, .poll, .waiting),
        .unseen(at: 1, .keyDown(kVK_F13)),
        .at(1.003, .poll, .waiting),
        .unseen(at: 1.08, .keyUp(kVK_F13)),
        .at(1.083, .poll, .waiting),
        .at(1, .postKeyDown(kVK_F13), .showing(ModifierSet(), kVK_F13)),
        .at(1.08, .postKeyUp(kVK_F13), .showing(ModifierSet(), kVK_F13)),
        .unseen(at: 1.2, .keyDown(kVK_F13)),
        .at(1.203, .poll, .showing(ModifierSet(), kVK_F13)),
        .unseen(at: 1.28, .keyUp(kVK_F13)),
        .at(1.283, .poll, .showing(ModifierSet(), kVK_F13)),
        .at(1.2, .postKeyDown(kVK_F13), .recordedTwice(kVK_F13)),
    ]),
    RecordingScenario("Option alone, while the key state shows late the release of a key pressed before it", [
        .at(0, .press(.leftShift), .showing(ModifierSet(shift: .either))),
        .at(0.1, .postKeyDown(kVK_ANSI_A), .hint),
        .unseen(at: 0.105, .keyDown(kVK_ANSI_A)),
        .at(0.11, .poll, .hint),
        .at(0.2, .release(.leftShift), .hint),
        .at(0.3, .press(.leftOption), .showing(ModifierSet(option: .either))),
        .at(0.4, .postKeyUp(kVK_ANSI_A), .showing(ModifierSet(option: .either))),
        .unseen(at: 0.405, .keyUp(kVK_ANSI_A)),
        .at(0.41, .poll, .showing(ModifierSet(option: .either))),
        .at(0.5, .release(.leftOption), .showing(ModifierSet(option: .left))),
        .at(1, .advance, .recorded(ModifierSet(option: .left))),
    ]),
    RecordingScenario("Option alone, while the key state shows late a key whose key-up never arrived and that was pressed again", [
        .at(0, .press(.leftShift), .showing(ModifierSet(shift: .either))),
        .at(0.1, .postKeyDown(kVK_ANSI_A), .hint),
        .at(0.104, .postKeyDown(kVK_ANSI_A), .hint),
        .at(0.108, .postKeyUp(kVK_ANSI_A), .hint),
        .at(0.11, .release(.leftShift), .hint),
        .at(0.112, .press(.leftOption), .showing(ModifierSet(option: .either))),
        .unseen(at: 0.115, .keyDown(kVK_ANSI_A)),
        .at(0.116, .poll, .showing(ModifierSet(option: .either))),
        .unseen(at: 0.117, .keyUp(kVK_ANSI_A)),
        .at(0.118, .poll, .showing(ModifierSet(option: .either))),
        .unseen(at: 0.119, .keyDown(kVK_ANSI_A)),
        .at(0.12, .poll, .showing(ModifierSet(option: .either))),
        .unseen(at: 0.122, .keyUp(kVK_ANSI_A)),
        .at(0.124, .poll, .showing(ModifierSet(option: .either))),
        .at(0.3, .release(.leftOption), .showing(ModifierSet(option: .left))),
        .at(0.7, .advance, .recorded(ModifierSet(option: .left))),
    ]),
    RecordingScenario("Option alone, while the key state shows late a key pressed again before its release showed", [
        .at(0, .press(.leftShift), .showing(ModifierSet(shift: .either))),
        .at(0.1, .postKeyDown(kVK_ANSI_A), .hint),
        .unseen(at: 0.115, .keyDown(kVK_ANSI_A)),
        .at(0.12, .poll, .hint),
        .at(0.2, .postKeyUp(kVK_ANSI_A), .hint),
        .at(0.21, .postKeyDown(kVK_ANSI_A), .hint),
        .at(0.212, .poll, .hint),
        .unseen(at: 0.215, .keyUp(kVK_ANSI_A)),
        .at(0.22, .poll, .hint),
        .unseen(at: 0.225, .keyDown(kVK_ANSI_A)),
        .at(0.23, .poll, .hint),
        .at(0.3, .release(.leftShift), .hint),
        .at(0.4, .press(.leftOption), .showing(ModifierSet(option: .either))),
        .at(0.5, .postKeyUp(kVK_ANSI_A), .showing(ModifierSet(option: .either))),
        .unseen(at: 0.515, .keyUp(kVK_ANSI_A)),
        .at(0.52, .poll, .showing(ModifierSet(option: .either))),
        .at(0.6, .release(.leftOption), .showing(ModifierSet(option: .left))),
        .at(1.1, .advance, .recorded(ModifierSet(option: .left))),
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
