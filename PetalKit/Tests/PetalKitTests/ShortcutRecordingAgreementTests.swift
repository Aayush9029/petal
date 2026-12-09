import Carbon.HIToolbox
import Foundation
import Shared
@testable import ShortcutClient
import Testing

struct ShortcutRecordingAgreementTests {
    @Test
    func `every trigger that the recorder stores fires on the keys that recorded it`() {
        var random = SplitMix64(state: 2026)
        var recorded = 0
        for _ in 0 ..< 20000 {
            guard let (trigger, steps) = Gesture.record(using: &random) else { continue }
            recorded += 1
            guard Gesture.fires(trigger, on: steps) else {
                Issue.record("\(trigger) does not fire on \(steps.map(\.description).joined(separator: ", "))")
                return
            }
        }
        #expect(recorded > 2000)
    }
}

private struct TimedStep: CustomStringConvertible {
    enum Action {
        case press(ModifierKey)
        case release(ModifierKey)
        case keyDown(KeyCode)
        case keyRepeat(KeyCode)
        case keyUp(KeyCode)
        case wait
    }

    var time: TimeInterval
    var action: Action

    var description: String { "\(time) \(action)" }

    func event(on keyboard: inout ShortcutKeyboard) -> InputEvent? {
        switch action {
        case let .press(modifier): keyboard.press(modifier, at: time)
        case let .release(modifier): keyboard.release(modifier, at: time)
        case let .keyDown(key): keyboard.press(key, at: time)
        case let .keyRepeat(key): keyboard.autoRepeat(key, at: time)
        case let .keyUp(key): keyboard.release(key, at: time)
        case .wait: nil
        }
    }
}

private enum Gesture {
    static let modifiers: [ModifierKey] = [.leftShift, .rightShift, .leftCommand, .rightCommand, .leftOption, .rightControl, .function]
    static let keys = [kVK_ANSI_A, kVK_Space, kVK_F13, kVK_LeftArrow, kVK_ForwardDelete, kVK_Escape].map { KeyCode(rawValue: UInt16($0))! }

    static func record(using random: inout SplitMix64) -> (ShortcutTrigger, [TimedStep])? {
        var keyboard = ShortcutKeyboard()
        var recording = ShortcutRecording(action: .dictate)
        var steps: [TimedStep] = []
        var time = 0.0
        for _ in 0 ..< 12 {
            time += Double.random(in: 0.01 ... 0.8, using: &random)
            let step = TimedStep(time: time, action: nextAction(keyboard, using: &random))
            steps.append(step)
            if let event = step.event(on: &keyboard) { recording.handle(event) } else { recording.advance(to: time) }
            if case .recorded = recording.status { break }
        }
        recording.advance(to: time + 1)
        guard case let .recorded(trigger) = recording.status else { return nil }
        return (trigger, steps)
    }

    static func fires(_ trigger: ShortcutTrigger, on steps: [TimedStep]) -> Bool {
        var keyboard = ShortcutKeyboard()
        let events = steps.map { ($0.time, $0.event(on: &keyboard)) }
        switch trigger.route {
        case let .hotKey(keyCode, modifiers):
            return events.contains { _, event in event.map { carbonHotKeyFires(keyCode: keyCode, modifiers: modifiers, on: $0) } ?? false }
        case .eventTap:
            var matcher = ShortcutMatcher()
            var reported = matcher.setTriggers([.dictate: trigger])
            for (time, event) in events {
                reported += event.map { matcher.handle($0).events } ?? matcher.advance(to: time)
            }
            reported += matcher.advance(to: (steps.last?.time ?? 0) + 5)
            return reported.contains { if case .pressed = $0 { true } else { false } }
        }
    }

    private static func carbonHotKeyFires(keyCode: Int, modifiers: Int, on event: InputEvent) -> Bool {
        guard case let .keyDown(key, isRepeat: false) = event.kind, Int(key.rawValue) == keyCode else { return false }
        let held = [(event.flags.control, controlKey), (event.flags.option, optionKey), (event.flags.shift, shiftKey), (event.flags.command, cmdKey)]
        return held.reduce(0) { $0 | ($1.0.isEmpty ? 0 : $1.1) } == modifiers
    }

    private static func nextAction(_ keyboard: ShortcutKeyboard, using random: inout SplitMix64) -> TimedStep.Action {
        var actions: [TimedStep.Action] = [.wait]
        for modifier in modifiers {
            actions.append(keyboard.modifiersDown.contains(modifier) ? .release(modifier) : .press(modifier))
        }
        for key in keys {
            if keyboard.keysDown.contains(key) {
                actions += [.keyUp(key), .keyRepeat(key)]
            } else {
                actions.append(.keyDown(key))
            }
        }
        return actions.randomElement(using: &random)!
    }
}
