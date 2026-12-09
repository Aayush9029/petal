import Carbon.HIToolbox
import CoreGraphics
import Foundation
import Shared
@testable import ShortcutClient
import Testing

struct RecordingScenario: CustomTestStringConvertible, Sendable {
    var testDescription: String
    var recording: ShortcutRecording
    var steps: [RecordingStep]

    init(_ name: String, recording: ShortcutRecording = ShortcutRecording(action: .dictate), _ steps: [RecordingStep]) {
        testDescription = name
        self.recording = recording
        self.steps = steps
    }

    func run(systemCountsKeyDowns: Bool = true) {
        var recording = recording
        var keyboard = ShortcutKeyboard()
        var systemKeyDowns: UInt32 = 0
        var hasBegun = false
        for (index, step) in steps.enumerated() {
            if step.expected != nil, !hasBegun {
                recording.countSystemKeyDowns(systemKeyDowns)
                hasBegun = true
            }
            if systemCountsKeyDowns, step.action.isKeyDownOfTheKeyboard { systemKeyDowns += 1 }
            step.run(on: &recording, &keyboard, systemKeyDowns: systemKeyDowns)
            guard let expected = step.expected else { continue }
            #expect(recording.status == expected, "step \(index + 1): \(step.action) at \(step.time)")
        }
    }
}

struct RecordingStep: Sendable {
    enum Action: Sendable {
        case press(ModifierKey)
        case release(ModifierKey)
        case keyDown(Int)
        case keyRepeat(Int)
        case keyUp(Int)
        case post(ModifierKey, flags: CGEventFlags)
        case postKeyDown(Int)
        case mediaKey
        case advance

        var isKeyDownOfTheKeyboard: Bool {
            switch self {
            case .keyDown, .keyRepeat: true
            case .press, .release, .keyUp, .post, .postKeyDown, .mediaKey, .advance: false
            }
        }
    }

    var time: TimeInterval
    var action: Action
    var expected: ShortcutRecording.Status?

    static func at(_ time: TimeInterval, _ action: Action, _ expected: ShortcutRecording.Status) -> RecordingStep {
        RecordingStep(time: time, action: action, expected: expected)
    }

    static func unseen(at time: TimeInterval, _ action: Action) -> RecordingStep {
        RecordingStep(time: time, action: action, expected: nil)
    }

    func run(on recording: inout ShortcutRecording, _ keyboard: inout ShortcutKeyboard, systemKeyDowns: UInt32) {
        let isSeen = expected != nil
        if isSeen { recording.countSystemKeyDowns(systemKeyDowns) }
        let event: InputEvent
        switch action {
        case let .press(modifier): event = keyboard.press(modifier, at: time)
        case let .release(modifier): event = keyboard.release(modifier, at: time)
        case let .keyDown(code): event = keyboard.press(key(code), at: time)
        case let .keyRepeat(code): event = keyboard.autoRepeat(key(code), at: time)
        case let .keyUp(code): event = keyboard.release(key(code), at: time)
        case let .post(modifier, flags): event = InputEvent(modifier: modifier, rawFlags: flags.rawValue, time: time)
        case let .postKeyDown(code): event = keyboard.press(key(code), at: time)
        case .mediaKey: event = keyboard.mediaKey(at: time)
        case .advance: return recording.advance(to: time)
        }
        if isSeen { recording.handle(event) }
    }
}

extension ShortcutRecording.Status {
    static let waiting = listening(preview: nil, refusal: nil)
    static let hint = refused(.needsModifier)

    static func refused(_ refusal: ShortcutRecording.Refusal) -> Self {
        .listening(preview: nil, refusal: refusal)
    }

    static func showing(_ modifiers: ModifierSet = ModifierSet(), _ keyCode: Int? = nil, refusal: ShortcutRecording.Refusal? = nil) -> Self {
        .listening(preview: KeyChord(modifiers: modifiers, key: keyCode.map(key)), refusal: refusal)
    }

    static func recorded(_ modifiers: ModifierSet = ModifierSet(), _ keyCode: Int? = nil) -> Self {
        .recorded(.chord(KeyChord(modifiers: modifiers, key: keyCode.map(key))!))
    }

    static func recordedTwice(_ single: SingleKey) -> Self {
        .recorded(.doubleTap(single))
    }

    static func recordedTwice(_ keyCode: Int) -> Self {
        .recorded(.doubleTap(.key(key(keyCode))))
    }
}

private func key(_ code: Int) -> KeyCode {
    KeyCode(rawValue: UInt16(code))!
}
