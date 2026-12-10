import Carbon.HIToolbox
import CoreGraphics
import Foundation
import Shared
@testable import ShortcutClient
import Testing

struct Scenario: CustomTestStringConvertible, Sendable {
    var testDescription: String
    var trigger: ShortcutTrigger
    var matcher: ShortcutMatcher
    var steps: [Step]

    init(_ name: String, _ trigger: ShortcutTrigger, matcher: ShortcutMatcher = ShortcutMatcher(), _ steps: [Step]) {
        testDescription = name
        self.trigger = trigger
        self.matcher = matcher
        self.steps = steps
    }

    func run() {
        var matcher = matcher
        var keyboard = ShortcutKeyboard()
        #expect(matcher.setTriggers([.dictate: trigger]) == [])
        for (index, step) in steps.enumerated() {
            guard let output = step.run(on: &matcher, &keyboard) else { continue }
            #expect(output == step.expected, "step \(index + 1): \(step.action) at \(step.time)")
        }
    }
}

struct Step: Sendable {
    enum Action: Sendable {
        case press(ModifierKey)
        case release(ModifierKey)
        case keyDown(Int)
        case keyRepeat(Int)
        case keyUp(Int)
        case mediaKey
        case mediaKeyRepeat
        case click
        case post(Posted, flags: CGEventFlags)
        case advance
        case setTriggers(ShortcutTrigger?)
        case resync
    }

    enum Posted: Sendable {
        case keyDown(Int)
        case keyUp(Int)
        case modifier(ModifierKey)
        case click
    }

    var time: TimeInterval
    var action: Action
    var isDelivered = true
    var expected = ShortcutMatcher.Output(events: [], swallow: false)

    static func at(_ time: TimeInterval, _ action: Action, _ events: ShortcutMatcher.Event..., swallow: Bool = false) -> Step {
        Step(time: time, action: action, expected: ShortcutMatcher.Output(events: events, swallow: swallow))
    }

    static func lost(at time: TimeInterval, _ action: Action) -> Step {
        Step(time: time, action: action, isDelivered: false)
    }

    func run(on matcher: inout ShortcutMatcher, _ keyboard: inout ShortcutKeyboard) -> ShortcutMatcher.Output? {
        let event: InputEvent
        switch action {
        case let .press(modifier): event = keyboard.press(modifier, at: time)
        case let .release(modifier): event = keyboard.release(modifier, at: time)
        case let .keyDown(code): event = keyboard.press(key(code), at: time)
        case let .keyRepeat(code): event = keyboard.autoRepeat(key(code), at: time)
        case let .keyUp(code): event = keyboard.release(key(code), at: time)
        case .mediaKey: event = keyboard.mediaKey(at: time)
        case .mediaKeyRepeat: event = keyboard.mediaKey(isRepeat: true, at: time)
        case .click: event = keyboard.click(at: time)
        case let .post(posted, flags): event = posted.event(rawFlags: flags.rawValue, time: time)
        case .advance:
            return ShortcutMatcher.Output(events: matcher.advance(to: time), swallow: false)
        case let .setTriggers(trigger):
            return ShortcutMatcher.Output(events: matcher.setTriggers(trigger.map { [.dictate: $0] } ?? [:]), swallow: false)
        case .resync:
            let events = matcher.resync(held: keyboard.held, isKeyDown: keyboard.keysDown.contains, at: time)
            return ShortcutMatcher.Output(events: events, swallow: false)
        }
        return isDelivered ? matcher.handle(event) : nil
    }
}

private extension Step.Posted {
    func event(rawFlags: UInt64, time: TimeInterval) -> InputEvent {
        let flags = HeldModifiers(rawFlags: rawFlags)
        return switch self {
        case let .keyDown(code): InputEvent(kind: .keyDown(key(code), isRepeat: false), flags: flags, time: time)
        case let .keyUp(code): InputEvent(kind: .keyUp(key(code)), flags: flags, time: time)
        case let .modifier(modifier): InputEvent(modifier: modifier, rawFlags: rawFlags, time: time)
        case .click: InputEvent(kind: .mouseDown, flags: flags, time: time)
        }
    }
}

extension ShortcutTrigger {
    static let fn = trigger(ModifierSet(function: true))
    static let rightCommand = trigger(ModifierSet(command: .right))
    static let leftCommand = trigger(ModifierSet(command: .left))
    static let option = trigger(ModifierSet(option: .either))
    static let controlOption = trigger(ModifierSet(control: .either, option: .either))
    static let fnControl = trigger(ModifierSet(control: .either, function: true))
    static let rightOptionSpace = trigger(ModifierSet(option: .right), kVK_Space)
    static let leftOptionSpace = trigger(ModifierSet(option: .left), kVK_Space)
    static let fnSpace = trigger(ModifierSet(function: true), kVK_Space)
    static let fnOptionSpace = trigger(ModifierSet(option: .either, function: true), kVK_Space)
    static let rightControlF13 = trigger(ModifierSet(control: .right), kVK_F13)
    static let commandTwice = ShortcutTrigger.doubleTap(.modifier(.command, .either))
    static let rightCommandTwice = ShortcutTrigger.doubleTap(.modifier(.command, .right))
    static let leftCommandTwice = ShortcutTrigger.doubleTap(.modifier(.command, .left))
    static let fnTwice = ShortcutTrigger.doubleTap(.function)
    static let aTwice = ShortcutTrigger.doubleTap(.key(key(kVK_ANSI_A)))
    static let f13Twice = ShortcutTrigger.doubleTap(.key(key(kVK_F13)))
}

private func trigger(_ modifiers: ModifierSet, _ keyCode: Int? = nil) -> ShortcutTrigger {
    .chord(KeyChord(modifiers: modifiers, key: keyCode.map(key))!)
}

private func key(_ code: Int) -> KeyCode {
    KeyCode(rawValue: UInt16(code))!
}
