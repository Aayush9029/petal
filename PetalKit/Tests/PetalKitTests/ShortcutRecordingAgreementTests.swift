import Carbon.HIToolbox
import Foundation
import Shared
@testable import ShortcutClient
import Testing

struct ShortcutRecordingAgreementTests {
    @Test
    func `a recorded trigger fires on the events that recorded it, none without a key spans a taken key, and with no key taken the key state changes nothing`() {
        var random = SplitMix64(state: 2026)
        var recorded = 0
        var refusedForTakenKeys = 0
        for _ in 0 ..< 20000 {
            let gesture = Gesture(using: &random)
            let run = gesture.record(readingKeyState: true)
            if !gesture.takesAKey, run.statuses != gesture.record(readingKeyState: false).statuses {
                Issue.record("the key state changed the outcome with no key taken: \(gesture)")
                return
            }
            if run.statuses.contains(.listening(preview: nil, refusal: .keyTaken)) { refusedForTakenKeys += 1 }
            guard case let .recorded(trigger) = run.statuses.last else { continue }
            recorded += 1
            if !gesture.fires(trigger, upTo: run.end) {
                Issue.record("\(trigger) does not fire on \(gesture)")
                return
            }
            if trigger.isWithoutKey, gesture.keyWasTaken(during: run.end) {
                Issue.record("\(trigger) was recorded across a taken key: \(gesture)")
                return
            }
        }
        #expect(recorded > 2000)
        #expect(refusedForTakenKeys > 500)
    }

    @Test
    func `the key state stops nothing but a store of a shortcut without a key`() {
        var random = SplitMix64(state: 2028)
        var stopped = 0
        for _ in 0 ..< 20000 {
            let gesture = Gesture(using: &random)
            let run = gesture.record(readingKeyState: true)
            let blind = gesture.record(readingKeyState: false)
            guard let step = run.statuses.indices.first(where: { $0 < blind.statuses.count && run.statuses[$0] != blind.statuses[$0] }) else { continue }
            stopped += 1
            let blindBefore = step > 0 ? blind.statuses[step - 1] : .waiting
            let storeWithoutKey = blind.statuses[step].storesShortcutWithoutKey
            let pressWithoutKey = blindBefore.showsPressWithoutKey || (run.modifierHeld[step] && !blindBefore.showsKey)
            if !storeWithoutKey, run.statuses[step] != .refused(.keyTaken) || !pressWithoutKey {
                Issue.record("step \(step + 1) ends in \(run.statuses[step]) instead of \(blind.statuses[step]): \(gesture)")
                return
            }
        }
        #expect(stopped > 500)
    }

    @Test
    func `with the key state up to 20 ms behind the events, a gesture whose events all arrive ends as it does with no key state`() {
        var random = SplitMix64(state: 2027)
        var stored: [String: Int] = [:]
        for _ in 0 ..< 3000 {
            let gesture = Gesture(using: &random, delivered: true)
            let lag = Double.random(in: 0 ... 0.02, using: &random)
            let pollPhase = Double.random(in: 0 ..< 0.01, using: &random)
            let late = gesture.record(keyStateLag: lag, pollPhase: pollPhase)
            let blind = gesture.record(keyStateLag: nil, pollPhase: pollPhase)
            if let step = late.indices.first(where: { late[$0] != blind[$0] }) {
                Issue.record("with the key state \(lag) s behind, step \(step + 1) ends in \(late[step]) instead of \(blind[step]): \(gesture)")
                return
            }
            if case let .recorded(trigger) = late.last { stored[trigger.shape, default: 0] += 1 }
        }
        #expect(stored["lone key", default: 0] > 100)
        #expect(stored["double-tap of a key", default: 0] > 20)
        #expect(stored["shortcut without a key", default: 0] > 50)
    }
}

private struct TimedStep: CustomStringConvertible {
    enum Action {
        case press(ModifierKey)
        case release(ModifierKey)
        case keyDown(KeyCode)
        case keyRepeat(KeyCode)
        case keyUp(KeyCode)
        case taken(KeyCode)
        case takenUp(KeyCode)
        case keyUpLost(KeyCode)
        case wait
    }

    var time: TimeInterval
    var action: Action

    var description: String { "\(time) \(action)" }

    func event(on keyboard: inout ShortcutKeyboard) -> InputEvent? {
        switch action {
        case let .press(modifier): return keyboard.press(modifier, at: time)
        case let .release(modifier): return keyboard.release(modifier, at: time)
        case let .keyDown(key): return keyboard.press(key, at: time)
        case let .keyRepeat(key): return keyboard.autoRepeat(key, at: time)
        case let .keyUp(key): return keyboard.release(key, at: time)
        case let .taken(key):
            _ = keyboard.press(key, at: time)
            return nil
        case let .takenUp(key), let .keyUpLost(key):
            _ = keyboard.release(key, at: time)
            return nil
        case .wait: return nil
        }
    }
}

private struct Gesture: CustomStringConvertible {
    static let modifiers: [ModifierKey] = [.leftShift, .rightShift, .leftCommand, .rightCommand, .leftOption, .rightControl, .function]
    static let keys = [kVK_ANSI_A, kVK_Space, kVK_F13, kVK_LeftArrow, kVK_ForwardDelete, kVK_Escape].map { KeyCode(rawValue: UInt16($0))! }

    var heldFromStart: [KeyCode] = []
    var steps: [TimedStep] = []

    var description: String {
        "held from the start \(heldFromStart.map(\.rawValue)); " + steps.map(\.description).joined(separator: ", ")
    }

    var takesAKey: Bool {
        steps.contains { if case .taken = $0.action { true } else { false } }
    }

    /// With `delivered`, every key event arrives, no key is held from the start, and the gaps between steps reach down to 1 ms.
    init(using random: inout SplitMix64, delivered: Bool = false) {
        var keyboard = ShortcutKeyboard()
        for key in Self.keys where !delivered && Int.random(in: 0 ..< 12, using: &random) == 0 {
            heldFromStart.append(key)
            _ = keyboard.press(key, at: 0)
        }
        var taken: Set<KeyCode> = []
        var time = 0.0
        for _ in 0 ..< 12 {
            time += delivered && Bool.random(using: &random) ? Double.random(in: 0.001 ... 0.03, using: &random) : Double.random(in: 0.01 ... 0.8, using: &random)
            var actions: [TimedStep.Action] = [.wait]
            for modifier in Self.modifiers {
                actions.append(keyboard.modifiersDown.contains(modifier) ? .release(modifier) : .press(modifier))
            }
            for key in Self.keys {
                if taken.contains(key) {
                    actions.append(.takenUp(key))
                } else if keyboard.keysDown.contains(key) {
                    actions += [.keyUp(key), .keyUp(key), .keyRepeat(key)] + (delivered ? [] : [.keyUpLost(key)])
                } else {
                    actions += [.keyDown(key), .keyDown(key)] + (delivered ? [] : [.taken(key)])
                }
            }
            let step = TimedStep(time: time, action: actions.randomElement(using: &random)!)
            switch step.action {
            case let .taken(key): taken.insert(key)
            case let .takenUp(key): taken.remove(key)
            default: break
            }
            _ = step.event(on: &keyboard)
            steps.append(step)
        }
    }

    /// Returns the status after each step, whether a modifier is down then, and the index of the step that stored a
    /// trigger (or the count of steps).
    func record(readingKeyState: Bool) -> (statuses: [ShortcutRecording.Status], modifierHeld: [Bool], end: Int) {
        var keyboard = ShortcutKeyboard()
        for key in heldFromStart { _ = keyboard.press(key, at: 0) }
        func keysDown() -> Set<KeyCode> { readingKeyState ? keyboard.keysDown : [] }
        var recording = ShortcutRecording(action: .dictate, keysDown: keysDown())
        var statuses: [ShortcutRecording.Status] = []
        var modifierHeld: [Bool] = []
        for (index, step) in steps.enumerated() {
            if let event = step.event(on: &keyboard) {
                recording.handle(event, keysDown: keysDown())
            } else if case .wait = step.action {
                recording.advance(to: step.time, keysDown: keysDown())
            } else {
                recording.observe(keysDown: keysDown())
            }
            statuses.append(recording.status)
            modifierHeld.append(!keyboard.modifiersDown.isEmpty)
            if case .recorded = recording.status { return (statuses, modifierHeld, index) }
        }
        recording.advance(to: (steps.last?.time ?? 0) + 1, keysDown: keysDown())
        statuses.append(recording.status)
        modifierHeld.append(!keyboard.modifiersDown.isEmpty)
        return (statuses, modifierHeld, steps.count)
    }

    /// Plays the gesture on a clock, as the capture does: the key state is read at each event, at the end of each wait for a
    /// second press, and every 10 ms from `pollPhase`, and it shows each change `keyStateLag` after its event. With a nil lag
    /// the key state is never read. Returns the status after each step, and after a second more.
    func record(keyStateLag: TimeInterval?, pollPhase: TimeInterval) -> [ShortcutRecording.Status] {
        var keyboard = ShortcutKeyboard()
        var history: [(time: TimeInterval, keysDown: Set<KeyCode>)] = [(0, [])]
        let events = steps.map { step in
            defer { history.append((step.time, keyboard.keysDown)) }
            return step.event(on: &keyboard)
        }
        func keysDown(at time: TimeInterval) -> Set<KeyCode> {
            guard let keyStateLag else { return [] }
            return history.last { $0.time <= time - keyStateLag }?.keysDown ?? []
        }
        var recording = ShortcutRecording(action: .dictate, keysDown: [])
        var nextPoll = pollPhase
        func run(until time: TimeInterval) {
            while true {
                let deadline = recording.nextDeadline ?? .infinity
                guard min(deadline, nextPoll) < time else { return }
                if deadline <= nextPoll {
                    recording.advance(to: deadline, keysDown: keysDown(at: deadline))
                } else {
                    recording.observe(keysDown: keysDown(at: nextPoll))
                    nextPoll += 0.01
                }
            }
        }
        var statuses: [ShortcutRecording.Status] = []
        for (step, event) in zip(steps, events) {
            run(until: step.time)
            if let event {
                recording.handle(event, keysDown: keysDown(at: step.time))
            } else {
                recording.advance(to: step.time, keysDown: keysDown(at: step.time))
            }
            statuses.append(recording.status)
        }
        run(until: (steps.last?.time ?? 0) + 1)
        statuses.append(recording.status)
        return statuses
    }

    func fires(_ trigger: ShortcutTrigger, upTo end: Int) -> Bool {
        var keyboard = ShortcutKeyboard()
        for key in heldFromStart { _ = keyboard.press(key, at: 0) }
        let played = steps.prefix(end + 1)
        let events = played.map { ($0.time, $0.event(on: &keyboard)) }
        switch trigger.route {
        case let .hotKey(keyCode, modifiers):
            return events.contains { _, event in event.map { carbonHotKeyFires(keyCode: keyCode, modifiers: modifiers, on: $0) } ?? false }
        case .eventTap:
            var matcher = ShortcutMatcher()
            var reported = matcher.setTriggers([.dictate: trigger])
            for (time, event) in events {
                reported += event.map { matcher.handle($0).events } ?? matcher.advance(to: time)
            }
            reported += matcher.advance(to: (played.last?.time ?? 0) + 5)
            return reported.contains { if case .pressed = $0 { true } else { false } }
        }
    }

    func keyWasTaken(during end: Int) -> Bool {
        let storedAt = end < steps.count ? steps[end].time : (steps.last?.time ?? 0) + 1
        var modifiersDown = 0
        var gestureBegan = 0.0
        var takenDown: [KeyCode: TimeInterval] = [:]
        var takenSpans: [(down: TimeInterval, up: TimeInterval)] = []
        for step in steps.prefix(end) {
            switch step.action {
            case .press:
                if modifiersDown == 0 { gestureBegan = step.time }
                modifiersDown += 1
            case .release: modifiersDown -= 1
            case let .taken(key): takenDown[key] = step.time
            case let .takenUp(key): takenSpans.append((takenDown.removeValue(forKey: key)!, step.time))
            default: break
            }
        }
        takenSpans += takenDown.values.map { ($0, .infinity) }
        return takenSpans.contains { $0.down <= storedAt && $0.up > gestureBegan }
    }

    private func carbonHotKeyFires(keyCode: Int, modifiers: Int, on event: InputEvent) -> Bool {
        guard case let .keyDown(key, isRepeat: false) = event.kind, Int(key.rawValue) == keyCode else { return false }
        let held = [(event.flags.control, controlKey), (event.flags.option, optionKey), (event.flags.shift, shiftKey), (event.flags.command, cmdKey)]
        return held.reduce(0) { $0 | ($1.0.isEmpty ? 0 : $1.1) } == modifiers
    }
}

private extension ShortcutRecording.Status {
    var showsPressWithoutKey: Bool {
        if case let .listening(preview?, _) = self { preview.key == nil } else { false }
    }

    var showsKey: Bool {
        if case let .listening(preview?, _) = self { preview.key != nil } else { false }
    }

    var storesShortcutWithoutKey: Bool {
        if case let .recorded(trigger) = self { trigger.isWithoutKey } else { false }
    }
}

private extension ShortcutTrigger {
    var isWithoutKey: Bool {
        switch self {
        case let .chord(chord): chord.key == nil
        case let .doubleTap(single): single.chord.key == nil
        }
    }

    var shape: String {
        switch self {
        case _ where isWithoutKey: "shortcut without a key"
        case .doubleTap: "double-tap of a key"
        case let .chord(chord): chord.modifiers == ModifierSet() ? "lone key" : "chord with a key"
        }
    }
}
