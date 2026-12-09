import Carbon.HIToolbox
import CoreGraphics
import Foundation
import Shared
@testable import ShortcutClient
import Testing

struct RecordingScenario: CustomTestStringConvertible, Sendable {
    var testDescription: String
    var doubleTapInterval: TimeInterval
    var steps: [RecordingStep]

    init(_ name: String, doubleTapInterval: TimeInterval = ShortcutTrigger.doubleTapInterval, _ steps: [RecordingStep]) {
        testDescription = name
        self.doubleTapInterval = doubleTapInterval
        self.steps = steps
    }

    func run(readsKeyState: Bool = true) {
        var keyboard = ShortcutKeyboard()
        var recording: ShortcutRecording?
        for (index, step) in steps.enumerated() {
            if step.expected != nil, recording == nil {
                recording = ShortcutRecording(
                    action: .dictate, keysDown: readsKeyState ? keyboard.keysDown : [], doubleTapInterval: doubleTapInterval
                )
            }
            let event = step.action.event(on: &keyboard, at: step.time)
            guard let expected = step.expected, var current = recording else { continue }
            let keysDown = readsKeyState ? keyboard.keysDown : []
            if let event {
                current.handle(event, keysDown: keysDown)
            } else if case .advance = step.action {
                current.advance(to: step.time, keysDown: keysDown)
            } else {
                current.observe(keysDown: keysDown)
            }
            recording = current
            #expect(current.status == expected, "step \(index + 1): \(step.action) at \(step.time)")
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
        case postKeyUp(Int)
        case mediaKey
        case poll
        case advance

        func event(on keyboard: inout ShortcutKeyboard, at time: TimeInterval) -> InputEvent? {
            switch self {
            case let .press(modifier): keyboard.press(modifier, at: time)
            case let .release(modifier): keyboard.release(modifier, at: time)
            case let .keyDown(code): keyboard.press(key(code), at: time)
            case let .keyRepeat(code): keyboard.autoRepeat(key(code), at: time)
            case let .keyUp(code): keyboard.release(key(code), at: time)
            case let .post(modifier, flags): InputEvent(modifier: modifier, rawFlags: flags.rawValue, time: time)
            case let .postKeyDown(code): keyboard.posted(key(code), isDown: true, at: time)
            case let .postKeyUp(code): keyboard.posted(key(code), isDown: false, at: time)
            case .mediaKey: keyboard.mediaKey(at: time)
            case .poll, .advance: nil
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
