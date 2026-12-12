import Carbon.HIToolbox
import Shared
@testable import ShortcutClient
import Testing

@MainActor
struct RecorderFaceTests {
    @Test
    func `with no shortcut the recorder offers to record and has no trailing control`() {
        expect(nil, .idle, shows: .record, trailing: nil)
        expect(nil, .confirmed, shows: .record, trailing: nil)
    }

    @Test
    func `a stored shortcut shows its key caps and a control that clears it`() {
        expect(fnAlone, .idle, shows: .keys(["fn"]), trailing: .clear)
        expect(.doubleTap(.function), .idle, shows: .keys(["fn", "fn"]), trailing: .clear)
        expect(rightOptionSpace, .idle, shows: .keys(["Right ⌥", "Space"]), trailing: .clear)
    }

    @Test
    func `right after a recording the trailing control confirms and does not clear`() {
        expect(fnAlone, .confirmed, shows: .keys(["fn"]), trailing: .confirmed)
    }

    @Test
    func `while listening the recorder shows the prompt, the keys so far or the hint, and a control that cancels`() {
        var keyboard = ShortcutKeyboard()
        var recording = ShortcutRecording(action: .dictate, keysDown: [])
        expect(fnAlone, .listening(recording), shows: .prompt, trailing: .cancel)

        recording.handle(keyboard.press(.leftControl, at: 0), keysDown: keyboard.keysDown)
        recording.handle(keyboard.press(.rightOption, at: 0.1), keysDown: keyboard.keysDown)
        expect(fnAlone, .listening(recording), shows: .keys(["⌃", "Right ⌥"]), trailing: .cancel)

        keyboard = ShortcutKeyboard()
        recording = ShortcutRecording(action: .dictate, keysDown: [])
        recording.handle(keyboard.press(KeyCode(rawValue: UInt16(kVK_ANSI_A))!, at: 1), keysDown: keyboard.keysDown)
        recording.handle(keyboard.release(KeyCode(rawValue: UInt16(kVK_ANSI_A))!, at: 1.1), keysDown: keyboard.keysDown)
        recording.advance(to: 2, keysDown: keyboard.keysDown)
        expect(nil, .listening(recording), shows: .prompt, trailing: .cancel, hint: .needsModifier)
    }

    @Test(arguments: [
        (ShortcutRecording.Refusal.needsModifier, "Add ⌃, ⌥, ⌘ or fn to this key."),
        (.bothSides, "Use one side of that modifier."),
        (.keyTaken, "macOS or another app uses that key."),
    ])
    func `each refusal shows the hint that says what to change`(refusal: ShortcutRecording.Refusal, hint: String) {
        #expect(refusal.text == hint)
    }

    @Test
    func `the cross cancels or clears and the checkmark confirms`() {
        #expect(RecorderFace.Trailing.cancel.symbolName == "xmark.circle.fill")
        #expect(RecorderFace.Trailing.clear.symbolName == "xmark.circle.fill")
        #expect(RecorderFace.Trailing.confirmed.symbolName == "checkmark.circle.fill")
    }

    private func expect(
        _ trigger: ShortcutTrigger?, _ phase: ShortcutCapture.Phase, shows content: RecorderFace.Content, trailing: RecorderFace.Trailing?,
        hint: ShortcutRecording.Refusal? = nil, sourceLocation: SourceLocation = #_sourceLocation
    ) {
        let face = RecorderFace(trigger: trigger, phase: phase) { $0.keyCaps { _ in nil } }

        #expect(face.content == content, sourceLocation: sourceLocation)
        #expect(face.trailing == trailing, sourceLocation: sourceLocation)
        #expect(face.hint == hint, sourceLocation: sourceLocation)
    }
}

private let fnAlone = ShortcutTrigger.chord(SingleKey.function.chord)
private let rightOptionSpace = ShortcutTrigger.chord(KeyChord(modifiers: ModifierSet(option: .right), key: KeyCode(rawValue: UInt16(kVK_Space))!))
