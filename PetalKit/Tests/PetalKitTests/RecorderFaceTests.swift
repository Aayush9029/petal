import Carbon.HIToolbox
import Dependencies
import Shared
@testable import ShortcutClient
import SwiftUI
import Testing

@MainActor
struct RecorderFaceTests {
    @Test
    func `face content, trailing control, and hint reflect idle, stored, confirmed, and listening phases`() {
        expect(nil, .idle, shows: .record, trailing: nil)
        expect(nil, .confirmed, shows: .record, trailing: nil)
        expect(fnAlone, .idle, shows: .keys(["fn"]), trailing: .clear)
        expect(.doubleTap(.function), .idle, shows: .keys(["fn", "fn"]), trailing: .clear)
        expect(rightOptionSpace, .idle, shows: .keys(["Right ⌥", "Space"]), trailing: .clear)
        expect(fnAlone, .confirmed, shows: .keys(["fn"]), trailing: .confirmed)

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

    @Test
    func `clicking the trailing control keeps a confirmed shortcut, cancels while listening, and clears while idle`() {
        let capture = withDependencies { $0.continuousClock = TestClock() } operation: { ShortcutCapture() }
        var keyboard = EventKeyboard()
        var activePauses = 0
        let suspend: () -> ShortcutSuspension? = {
            activePauses += 1
            return ShortcutSuspension { activePauses -= 1 }
        }
        let start = ProcessInfo.processInfo.systemUptime
        var setting = ShortcutSetting.off
        var writes = 0
        let binding = Binding(get: { setting }, set: { writes += 1; setting = $0 })
        func trailing() -> RecorderFace.Trailing? {
            RecorderFace(trigger: ShortcutAction.dictate.acceptedTrigger(in: setting), phase: capture.phase) { _ in [] }.trailing
        }

        capture.begin(for: .dictate, suspend: suspend) { binding.wrappedValue = .on($0) }
        _ = capture.handle(keyboard.press(.function, at: start))
        _ = capture.handle(keyboard.release(.function, at: start + 0.1))
        capture.advance(to: start + 0.6)

        #expect(trailing() == .confirmed)
        trailing()?.click(capture: capture, setting: binding)
        #expect(setting == .on(fnAlone))
        #expect(writes == 1)

        capture.begin(for: .dictate, suspend: suspend) { binding.wrappedValue = .on($0) }
        #expect(trailing() == .cancel)
        trailing()?.click(capture: capture, setting: binding)
        #expect(capture.phase == .idle)
        #expect(activePauses == 0)
        #expect(setting == .on(fnAlone))
        #expect(writes == 1)

        #expect(trailing() == .clear)
        trailing()?.click(capture: capture, setting: binding)
        #expect(setting == .off)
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
