import Carbon.HIToolbox
import Shared
@testable import ShortcutClient
import Testing

struct ShortcutRecordingTests {
    @Test(arguments: chords)
    func `keyed and modifier chords store exact sides and drop the macOS Fn flag`(scenario: RecordingScenario) {
        scenario.run()
    }

    @Test(arguments: singlePresses)
    func `a single press waits for a second press before storing and ignores pre-held keys`(scenario: RecordingScenario) {
        scenario.run()
    }

    @Test(arguments: doubleTaps)
    func `a clean second press records a double-tap while intervening input rules it out`(scenario: RecordingScenario) {
        scenario.run()
    }

    @Test(arguments: refusals)
    func `refused triggers show the hint and block modifier-only shortcuts until every modifier is up`(scenario: RecordingScenario) {
        scenario.run()
    }

    @Test(arguments: takenKeys)
    func `taken keys and media keys refuse only shortcuts without a key, even with lagged key state`(scenario: RecordingScenario) {
        scenario.run()
    }

    @Test(arguments: endings)
    func `Escape alone cancels, and Tab alone or Shift-Tab moves focus on without storing`(scenario: RecordingScenario) {
        scenario.run()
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

private let chords: [RecordingScenario] = [
    RecordingScenario("left or both sides store as either, right stores as right, and mixed groups keep each side", [
        .at(0, .press(.leftCommand), .showing(ModifierSet(command: .either))),
        .at(0.1, .press(.rightShift), .showing(ModifierSet(shift: .right, command: .either))),
        .at(0.2, .press(.rightControl), .showing(ModifierSet(control: .right, shift: .right, command: .either))),
        .at(0.3, .keyDown(kVK_ANSI_D), .recorded(ModifierSet(control: .right, shift: .right, command: .either), kVK_ANSI_D)),
    ]),
    RecordingScenario("both keys of one group down store as either side in a keyed chord", [
        .at(0, .press(.rightOption), .showing(ModifierSet(option: .right))),
        .at(0.1, .press(.leftOption), .showing(ModifierSet(option: .either))),
        .at(0.2, .keyDown(kVK_Space), .recorded(ModifierSet(option: .either), kVK_Space)),
    ]),
    RecordingScenario("Fn counts inside a chord, including Fn-Escape, and is stripped from Fn-flagged keys like F13", [
        .at(0, .press(.function), .showing(fn)),
        .at(0.1, .keyDown(kVK_Escape), .recorded(fn, kVK_Escape)),
    ]),
    RecordingScenario("a key that macOS flags with Fn stores no Fn", [
        .at(0, .press(.rightControl), .showing(ModifierSet(control: .right))),
        .at(0.2, .keyDown(kVK_F13), .recorded(ModifierSet(control: .right), kVK_F13)),
    ]),
    RecordingScenario("a modifier held before recording began still counts because the key event carries it", [
        .unseen(at: 0, .press(.rightOption)),
        .at(1, .keyDown(kVK_Space), .recorded(ModifierSet(option: .right), kVK_Space)),
    ]),
    RecordingScenario("modifier-only chords keep exact sides when the first modifier comes up", [
        .at(0, .press(.rightControl), .showing(ModifierSet(control: .right))),
        .at(0.1, .press(.leftShift), .showing(ModifierSet(control: .right, shift: .either))),
        .at(0.3, .release(.leftShift), .recorded(ModifierSet(control: .right, shift: .left))),
    ]),
    RecordingScenario("Fn with Control records when Fn comes up", [
        .at(0, .press(.function), .showing(fn)),
        .at(0.1, .press(.leftControl), .showing(ModifierSet(control: .either, function: true))),
        .at(0.3, .release(.function), .recorded(ModifierSet(control: .left, function: true))),
    ]),
]

private let singlePresses: [RecordingScenario] = [
    RecordingScenario("Fn alone waits out the exact double-tap interval after release", doubleTapInterval: 0.5, [
        .at(0.75, .press(.function), .showing(fn)),
        .at(1, .release(.function), .showing(fn)),
        .at(1.25, .advance, .showing(fn)),
        .at(1.5, .advance, .recorded(fn)),
    ]),
    RecordingScenario("left and right modifiers keep their side, and unsided flags store as either", [
        .at(0, .post(.leftOption, flags: .maskAlternate), .showing(ModifierSet(option: .either))),
        .at(0.1, .post(.leftOption, flags: []), .showing(ModifierSet(option: .either))),
        .at(0.6, .advance, .recorded(ModifierSet(option: .either))),
    ]),
    RecordingScenario("left Option alone keeps its side on release", [
        .at(0, .press(.leftOption), .showing(ModifierSet(option: .either))),
        .at(0.1, .release(.leftOption), .showing(ModifierSet(option: .left))),
        .at(0.6, .advance, .recorded(ModifierSet(option: .left))),
    ]),
    RecordingScenario("F13 pressed while Fn is down records F13 alone", [
        .at(0, .press(.function), .showing(fn)),
        .at(0.1, .keyDown(kVK_F13), .showing(ModifierSet(), kVK_F13)),
        .at(0.2, .keyUp(kVK_F13), .showing(ModifierSet(), kVK_F13)),
        .at(0.3, .release(.function), .showing(ModifierSet(), kVK_F13)),
        .at(0.7, .advance, .recorded(ModifierSet(), kVK_F13)),
    ]),
    RecordingScenario("a held key that repeats is one press", [
        .at(0, .keyDown(kVK_F13), .showing(ModifierSet(), kVK_F13)),
        .at(0.5, .keyRepeat(kVK_F13), .showing(ModifierSet(), kVK_F13)),
        .at(0.7, .keyUp(kVK_F13), .showing(ModifierSet(), kVK_F13)),
        .at(1.2, .advance, .recorded(ModifierSet(), kVK_F13)),
    ]),
    RecordingScenario("a pre-held key repeating or a pre-held modifier releasing records nothing", [
        .unseen(at: 0, .keyDown(kVK_F13)),
        .unseen(at: 0, .press(.leftOption)),
        .at(1, .keyRepeat(kVK_F13), .waiting),
        .at(1.1, .keyUp(kVK_F13), .waiting),
        .at(1.2, .release(.leftOption), .waiting),
        .at(2, .advance, .waiting),
    ]),
    RecordingScenario("a late second press or another key ends the wait and stores the first press", [
        .at(0, .press(.leftCommand), .showing(ModifierSet(command: .either))),
        .at(0.1, .release(.leftCommand), .showing(ModifierSet(command: .left))),
        .at(0.3, .press(.rightCommand), .recorded(ModifierSet(command: .left))),
    ]),
    RecordingScenario("a second press after the interval settles the first press without a timer", doubleTapInterval: 0.5, [
        .at(0.75, .press(.function), .showing(fn)),
        .at(1, .release(.function), .showing(fn)),
        .at(1.625, .press(.function), .recorded(fn)),
    ]),
]

private let doubleTaps: [RecordingScenario] = [
    RecordingScenario("the interval runs from first release and counts at the boundary", doubleTapInterval: 0.5, [
        .at(0, .press(.rightCommand), .showing(ModifierSet(command: .right))),
        .at(1, .release(.rightCommand), .showing(ModifierSet(command: .right))),
        .at(1.5, .press(.rightCommand), .recordedTwice(.modifier(.command, .right))),
    ]),
    RecordingScenario("left Shift twice keeps its side", [
        .at(0, .press(.leftShift), .showing(ModifierSet(shift: .either))),
        .at(0.1, .release(.leftShift), .showing(ModifierSet(shift: .left))),
        .at(0.3, .press(.leftShift), .recordedTwice(.modifier(.shift, .left))),
    ]),
    RecordingScenario("a letter twice ignores repeats of the first press and restarts after a late press", [
        .at(0, .keyDown(kVK_ANSI_A), .showing(ModifierSet(), kVK_ANSI_A)),
        .at(0.5, .keyRepeat(kVK_ANSI_A), .showing(ModifierSet(), kVK_ANSI_A)),
        .at(0.6, .keyUp(kVK_ANSI_A), .showing(ModifierSet(), kVK_ANSI_A)),
        .at(1.2, .keyDown(kVK_ANSI_A), .showing(ModifierSet(), kVK_ANSI_A)),
        .at(1.3, .keyUp(kVK_ANSI_A), .showing(ModifierSet(), kVK_ANSI_A)),
        .at(1.5, .keyDown(kVK_ANSI_A), .recordedTwice(kVK_ANSI_A)),
    ]),
    RecordingScenario("a modifier pressed while Space is down rules out a double-tap", [
        .at(0, .keyDown(kVK_Space), .showing(ModifierSet(), kVK_Space)),
        .at(0.05, .press(.leftShift), .hint),
        .at(0.1, .keyUp(kVK_Space), .hint),
        .at(0.15, .release(.leftShift), .hint),
        .at(0.2, .keyDown(kVK_Space), .showing(ModifierSet(), kVK_Space)),
        .at(0.25, .keyUp(kVK_Space), .showing(ModifierSet(), kVK_Space)),
        .at(0.7, .advance, .hint),
    ]),
    RecordingScenario("a repeat of another key settles a waiting press or drops a held lone modifier", [
        .unseen(at: 0, .keyDown(kVK_ANSI_A)),
        .at(1, .press(.function), .showing(fn)),
        .at(1.05, .keyRepeat(kVK_ANSI_A), .waiting),
        .at(1.1, .release(.function), .waiting),
        .at(1.2, .press(.function), .showing(fn)),
        .at(1.3, .release(.function), .showing(fn)),
        .at(1.35, .keyRepeat(kVK_ANSI_A), .recorded(fn)),
    ]),
    RecordingScenario("F13 with a modifier pressed while it is down stores F13 alone at once", [
        .at(0, .keyDown(kVK_F13), .showing(ModifierSet(), kVK_F13)),
        .at(0.05, .press(.rightCommand), .recorded(ModifierSet(), kVK_F13)),
    ]),
]

private let refusals: [RecordingScenario] = [
    RecordingScenario("a bare letter shows the hint after the wait and leaves the recording open", [
        .at(0, .keyDown(kVK_ANSI_A), .showing(ModifierSet(), kVK_ANSI_A)),
        .at(0.1, .keyUp(kVK_ANSI_A), .showing(ModifierSet(), kVK_ANSI_A)),
        .at(0.6, .advance, .hint),
        .at(1, .press(.leftOption), .showing(ModifierSet(option: .either))),
        .at(1.2, .keyDown(kVK_ANSI_A), .recorded(ModifierSet(option: .either), kVK_ANSI_A)),
    ]),
    RecordingScenario("an arrow pressed while Fn is down is refused as the arrow alone", [
        .at(0, .press(.function), .showing(fn)),
        .at(0.1, .keyDown(kVK_LeftArrow), .showing(ModifierSet(), kVK_LeftArrow)),
        .at(0.2, .keyUp(kVK_LeftArrow), .showing(ModifierSet(), kVK_LeftArrow)),
        .at(0.3, .release(.function), .showing(ModifierSet(), kVK_LeftArrow)),
        .at(0.7, .advance, .hint),
    ]),
    RecordingScenario("Shift with a letter or Escape refuses immediately and blocks modifier-only shortcuts until Shift is up", [
        .at(0, .press(.leftShift), .showing(ModifierSet(shift: .either))),
        .at(0.1, .keyDown(kVK_Escape), .hint),
        .at(0.2, .keyUp(kVK_Escape), .hint),
        .at(0.3, .press(.leftOption), .hint),
        .at(0.4, .release(.leftOption), .hint),
        .at(0.5, .release(.leftShift), .hint),
        .at(2, .advance, .hint),
    ]),
    RecordingScenario("a modifier pressed while a letter waits refuses the letter and starts a chord", [
        .at(0, .keyDown(kVK_ANSI_A), .showing(ModifierSet(), kVK_ANSI_A)),
        .at(0.1, .keyUp(kVK_ANSI_A), .showing(ModifierSet(), kVK_ANSI_A)),
        .at(0.3, .press(.leftOption), .showing(ModifierSet(option: .either), refusal: .needsModifier)),
        .at(0.5, .keyDown(kVK_Space), .recorded(ModifierSet(option: .either), kVK_Space)),
    ]),
    RecordingScenario("both sides of one modifier pressed alone are refused until both are up, then one key records", [
        .at(0, .press(.leftCommand), .showing(ModifierSet(command: .either))),
        .at(0.1, .press(.rightCommand), .showing(ModifierSet(command: .either))),
        .at(0.2, .release(.leftCommand), .refused(.bothSides)),
        .at(0.3, .press(.leftOption), .refused(.bothSides)),
        .at(0.4, .release(.leftOption), .refused(.bothSides)),
        .at(0.5, .release(.rightCommand), .refused(.bothSides)),
        .at(1, .press(.rightCommand), .showing(ModifierSet(command: .right))),
        .at(1.1, .release(.rightCommand), .showing(ModifierSet(command: .right))),
        .at(1.6, .advance, .recorded(ModifierSet(command: .right))),
    ]),
    RecordingScenario("a key pressed while a refusal lasts still records a keyed chord", [
        .at(0, .press(.leftOption), .showing(ModifierSet(option: .either))),
        .at(0.1, .mediaKey, .refused(.keyTaken)),
        .at(0.2, .press(.leftShift), .refused(.keyTaken)),
        .at(0.3, .keyDown(kVK_Space), .recorded(ModifierSet(option: .either, shift: .either), kVK_Space)),
    ]),
]

private let takenKeys: [RecordingScenario] = [
    RecordingScenario("a key taken while Option is held refuses Option until all modifiers are up, then the next press records", [
        .at(0, .press(.leftOption), .showing(ModifierSet(option: .either))),
        .unseen(at: 0.1, .keyDown(kVK_Space)),
        .at(0.11, .poll, .showing(ModifierSet(option: .either))),
        .unseen(at: 0.2, .keyUp(kVK_Space)),
        .at(0.21, .poll, .refused(.keyTaken)),
        .at(0.3, .press(.leftShift), .refused(.keyTaken)),
        .at(0.4, .release(.leftShift), .refused(.keyTaken)),
        .at(1.1, .release(.leftOption), .refused(.keyTaken)),
        .at(2, .press(.rightCommand), .showing(ModifierSet(command: .right))),
        .at(2.1, .release(.rightCommand), .showing(ModifierSet(command: .right))),
        .at(2.6, .advance, .recorded(ModifierSet(command: .right))),
    ]),
    RecordingScenario("a key taken during a modifier chord or while a lone modifier waits refuses the shortcut", [
        .at(0, .press(.leftControl), .showing(ModifierSet(control: .either))),
        .at(0.1, .press(.leftOption), .showing(ModifierSet(control: .either, option: .either))),
        .unseen(at: 0.2, .keyDown(kVK_Space)),
        .at(0.3, .release(.leftOption), .refused(.keyTaken)),
        .at(0.4, .release(.leftControl), .refused(.keyTaken)),
        .unseen(at: 0.5, .keyUp(kVK_Space)),
        .at(1, .press(.function), .showing(fn)),
        .at(1.1, .release(.function), .showing(fn)),
        .unseen(at: 1.2, .keyDown(kVK_F5)),
        .at(1.5, .advance, .refused(.keyTaken)),
    ]),
    RecordingScenario("a key taken between two presses of Fn blocks a double-tap", [
        .at(0, .press(.function), .showing(fn)),
        .at(0.1, .release(.function), .showing(fn)),
        .unseen(at: 0.15, .keyDown(kVK_F5)),
        .at(0.25, .press(.function), .refused(.keyTaken)),
        .at(0.3, .release(.function), .refused(.keyTaken)),
        .unseen(at: 0.35, .keyUp(kVK_F5)),
        .at(1, .advance, .refused(.keyTaken)),
    ]),
    RecordingScenario("a media key refuses a waiting key or held modifier", [
        .at(0, .keyDown(kVK_F13), .showing(ModifierSet(), kVK_F13)),
        .at(0.1, .keyUp(kVK_F13), .showing(ModifierSet(), kVK_F13)),
        .at(0.2, .mediaKey, .refused(.keyTaken)),
        .at(1, .advance, .refused(.keyTaken)),
    ]),
    RecordingScenario("a key whose key-up never arrived is detected as taken the next time it goes down", [
        .at(0, .press(.leftShift), .showing(ModifierSet(shift: .either))),
        .at(0.1, .keyDown(kVK_ANSI_A), .hint),
        .unseen(at: 0.2, .keyUp(kVK_ANSI_A)),
        .at(0.3, .release(.leftShift), .hint),
        .at(0.4, .press(.leftOption), .showing(ModifierSet(option: .either))),
        .unseen(at: 0.5, .keyDown(kVK_ANSI_A)),
        .at(0.6, .release(.leftOption), .showing(ModifierSet(option: .left))),
        .at(1, .advance, .refused(.keyTaken)),
    ]),
    RecordingScenario("a pre-held key or a taken key while recording a keyed shortcut changes nothing", [
        .unseen(at: 0, .keyDown(kVK_ANSI_A)),
        .at(1, .press(.function), .showing(fn)),
        .at(1.1, .release(.function), .showing(fn)),
        .at(1.2, .keyUp(kVK_ANSI_A), .showing(fn)),
        .at(1.5, .advance, .recorded(fn)),
    ]),
    RecordingScenario("a key taken while a lone key waits or a key remapped by another app changes nothing", [
        .at(0, .poll, .waiting),
        .unseen(at: 0.1, .keyDown(kVK_F14)),
        .at(0.1, .postKeyDown(kVK_F13), .showing(ModifierSet(), kVK_F13)),
        .at(0.15, .poll, .showing(ModifierSet(), kVK_F13)),
        .unseen(at: 0.2, .keyUp(kVK_F14)),
        .at(0.2, .postKeyUp(kVK_F13), .showing(ModifierSet(), kVK_F13)),
        .unseen(at: 0.25, .keyDown(kVK_Space)),
        .at(0.26, .poll, .showing(ModifierSet(), kVK_F13)),
        .unseen(at: 0.3, .keyUp(kVK_Space)),
        .at(0.31, .poll, .showing(ModifierSet(), kVK_F13)),
        .at(0.7, .advance, .recorded(ModifierSet(), kVK_F13)),
    ]),
    RecordingScenario("key state leading or lagging key events still records F13 twice without false refusal", [
        .at(0, .poll, .waiting),
        .at(0.1, .postKeyDown(kVK_F13), .showing(ModifierSet(), kVK_F13)),
        .unseen(at: 0.105, .keyDown(kVK_F13)),
        .at(0.11, .poll, .showing(ModifierSet(), kVK_F13)),
        .at(0.2, .postKeyUp(kVK_F13), .showing(ModifierSet(), kVK_F13)),
        .unseen(at: 0.205, .keyUp(kVK_F13)),
        .at(0.21, .poll, .showing(ModifierSet(), kVK_F13)),
        .unseen(at: 0.3, .keyDown(kVK_F13)),
        .at(0.302, .poll, .showing(ModifierSet(), kVK_F13)),
        .at(0.305, .postKeyDown(kVK_F13), .recordedTwice(kVK_F13)),
    ]),
]

private let endings: [RecordingScenario] = [
    RecordingScenario("Escape cancels immediately or while a single press waits", [
        .at(0, .press(.function), .showing(fn)),
        .at(0.1, .release(.function), .showing(fn)),
        .at(0.3, .keyDown(kVK_Escape), .cancelled),
        .at(2, .advance, .cancelled),
    ]),
    RecordingScenario("Tab alone or Shift-Tab moves focus on without storing", [
        .at(0, .press(.rightShift), .showing(ModifierSet(shift: .right))),
        .at(0.1, .keyDown(kVK_Tab), .tabbedAway),
    ]),
    RecordingScenario("Tab while a single press waits drops that press", [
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
