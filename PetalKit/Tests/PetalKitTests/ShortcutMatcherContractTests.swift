import Carbon.HIToolbox
import Foundation
import Shared
@testable import ShortcutClient
import Testing

struct ShortcutMatcherContractTests {
    static let seeds: Range<UInt64> = 0 ..< 200
    static let stepsPerRun = 2000

    @Test
    func `random input never breaks the contract of the matcher's output`() {
        var tally = Tally()
        for seed in Self.seeds {
            for losesEvents in [false, true] {
                var run = Run(seed: seed, losesEvents: losesEvents, keepsLog: false)
                do {
                    try run.run(steps: Self.stepsPerRun)
                } catch {
                    var replay = Run(seed: seed, losesEvents: losesEvents, keepsLog: true)
                    try? replay.run(steps: Self.stepsPerRun)
                    Issue.record("seed \(seed), events lost: \(losesEvents): \(error.message)\n\(replay.log.suffix(25).joined(separator: "\n"))")
                    return
                }
                tally.add(run.tally)
            }
        }

        #expect(tally.presses[.keyed, default: 0] > 0)
        #expect(tally.presses[.modifierOnly, default: 0] > 0)
        #expect(tally.presses[.doubleTap, default: 0] > 0)
        #expect(tally.abandons > 0)
        #expect(tally.swallows > 0)
    }
}

private struct Violation: Error {
    var message: String
}

private enum Shape {
    case keyed
    case modifierOnly
    case doubleTap
}

private struct Tally {
    var presses: [Shape: Int] = [:]
    var abandons = 0
    var swallows = 0

    mutating func add(_ other: Tally) {
        presses.merge(other.presses, uniquingKeysWith: +)
        abandons += other.abandons
        swallows += other.swallows
    }
}

private enum Input: Hashable {
    case modifier(ModifierKey)
    case key(KeyCode)
}

private struct Candidate {
    var trigger: ShortcutTrigger
    var inputs: [Input]

    var shape: Shape {
        switch trigger {
        case let .chord(chord): chord.key == nil ? .modifierOnly : .keyed
        case .doubleTap: .doubleTap
        }
    }

    var chordKey: KeyCode? {
        if case let .chord(chord) = trigger { chord.key } else { nil }
    }

    static let all = [
        Candidate(trigger: .fn, inputs: [.modifier(.function)]),
        Candidate(trigger: .rightCommand, inputs: [.modifier(.rightCommand)]),
        Candidate(trigger: .option, inputs: [.modifier(.leftOption), .modifier(.rightOption)]),
        Candidate(trigger: .controlOption, inputs: [.modifier(.leftControl), .modifier(.rightOption)]),
        Candidate(trigger: .rightOptionSpace, inputs: [.modifier(.rightOption), .key(key(kVK_Space))]),
        Candidate(trigger: .fnSpace, inputs: [.modifier(.function), .key(key(kVK_Space))]),
        Candidate(trigger: .rightControlF13, inputs: [.modifier(.rightControl), .key(key(kVK_F13))]),
        Candidate(trigger: .commandTwice, inputs: [.modifier(.leftCommand), .modifier(.rightCommand)]),
        Candidate(trigger: .fnTwice, inputs: [.modifier(.function)]),
        Candidate(trigger: .aTwice, inputs: [.key(key(kVK_ANSI_A))]),
        Candidate(trigger: .f13Twice, inputs: [.key(key(kVK_F13))]),
    ]
}

private struct Run {
    static let inputs = ModifierKey.allCases.map(Input.modifier)
        + [kVK_Space, kVK_ANSI_A, kVK_ANSI_C, kVK_F13, kVK_LeftArrow].map { Input.key(key($0)) }
    static let pauses = [0, 3, 20, 60, 120, 200, 450, 1100]

    let losesEvents: Bool
    let keepsLog: Bool
    var random: SplitMix64
    var matcher = ShortcutMatcher()
    var keyboard = ShortcutKeyboard()
    var milliseconds = 0
    var served: [ShortcutAction: Candidate] = [:]
    var openPresses: Set<ShortcutAction> = []
    var lastEventTime: [ShortcutAction: TimeInterval] = [:]
    var swallowedKeys: Set<KeyCode> = []
    var lastInput: Input?
    var log: [String] = []
    var tally = Tally()

    init(seed: UInt64, losesEvents: Bool, keepsLog: Bool) {
        self.losesEvents = losesEvents
        self.keepsLog = keepsLog
        random = SplitMix64(state: seed)
    }

    var now: TimeInterval { TimeInterval(milliseconds) / 1000 }

    mutating func run(steps: Int) throws(Violation) {
        try setTriggers(Dictionary(uniqueKeysWithValues: ShortcutAction.allCases.map { ($0, pick(Candidate.all)) }))
        for step in 1 ... steps {
            milliseconds += pick(Self.pauses)
            try act()
            if step.isMultiple(of: 250) {
                try releaseEverything()
            }
        }
        try check(matcher.setTriggers([:]).isEmpty, "a slot is still engaged after everything was released")
    }

    private mutating func act() throws(Violation) {
        switch Int.random(in: 0 ..< 100, using: &random) {
        case 0 ..< 58: try touchKeyboard()
        case 58 ..< 62: try deliver(keyboard.mediaKey(isRepeat: chance(0.3), at: now), "media key")
        case 62 ..< 68: try deliver(keyboard.click(at: now), "click")
        case 68 ..< 78: try advance()
        case 78 ..< 86: try fireTimer()
        case 86 ..< 93: try setTriggers(nextTriggers())
        default: try resync()
        }
    }

    private mutating func touchKeyboard() throws(Violation) {
        let down = Self.inputs.filter(isDown)
        if !down.isEmpty, chance([0.3, 0.6, 0.85][min(down.count, 3) - 1]) {
            let last = lastInput.flatMap { down.contains($0) && chance(0.5) ? $0 : nil }
            try release(last ?? pick(down))
            return
        }
        let input = nextInput()
        switch input {
        case _ where !isDown(input): try press(input)
        case let .key(key): try deliver(keyboard.autoRepeat(key, at: now), "repeat key \(key.rawValue)")
        case .modifier: try release(input)
        }
    }

    private mutating func nextInput() -> Input {
        if let lastInput, chance(0.35) { return lastInput }
        let relevant = ShortcutAction.allCases.flatMap { served[$0]?.inputs ?? [] }
        if !relevant.isEmpty, chance(0.5) { return pick(relevant) }
        return pick(Self.inputs)
    }

    private mutating func nextTriggers() -> [ShortcutAction: Candidate] {
        var wanted = served
        for action in ShortcutAction.allCases where chance(0.6) {
            wanted[action] = chance(0.15) ? nil : pick(Candidate.all)
        }
        return wanted
    }

    private mutating func press(_ input: Input) throws(Violation) {
        lastInput = input
        switch input {
        case let .modifier(modifier): try deliver(keyboard.press(modifier, at: now), "press \(modifier)")
        case let .key(key): try deliver(keyboard.press(key, at: now), "press key \(key.rawValue)")
        }
    }

    private mutating func release(_ input: Input) throws(Violation) {
        lastInput = input
        switch input {
        case let .modifier(modifier): try deliver(keyboard.release(modifier, at: now), "release \(modifier)")
        case let .key(key): try deliver(keyboard.release(key, at: now), "release key \(key.rawValue)")
        }
    }

    private mutating func releaseEverything() throws(Violation) {
        for input in Self.inputs.filter(isDown) {
            milliseconds += 10
            try release(input)
        }
        if losesEvents {
            try resync()
        }
        milliseconds += 5000
        try advance()
        try check(openPresses.isEmpty, "a press is still open after everything was released")
        try check(matcher.nextDeadline == nil, "a deadline is still pending after everything was released")
        try check(matcher.keysOfInterest.isEmpty, "a key is still of interest after everything was released")
    }

    private mutating func deliver(_ event: InputEvent, _ description: String) throws(Violation) {
        if losesEvents, chance(0.08) {
            note("\(description), lost")
            return
        }
        let output = matcher.handle(event)
        note("\(description) -> \(output)")
        try check(output.events)
        try checkSwallow(output, event.kind)
        try checkDeadline()
    }

    private mutating func advance() throws(Violation) {
        let events = matcher.advance(to: now)
        note("advance -> \(events)")
        try check(events)
        try checkDeadline()
    }

    private mutating func fireTimer() throws(Violation) {
        guard let deadline = matcher.nextDeadline else { return }
        milliseconds = max(milliseconds, Int((deadline * 1000).rounded(.up)))
        try advance()
    }

    private mutating func setTriggers(_ wanted: [ShortcutAction: Candidate]) throws(Violation) {
        let events = matcher.setTriggers(wanted.mapValues(\.trigger))
        served = wanted
        note("set triggers \(wanted.mapValues(\.trigger)) -> \(events)")
        try check(events)
    }

    private mutating func resync() throws(Violation) {
        let events = matcher.resync(held: keyboard.held, isKeyDown: keyboard.keysDown.contains, at: now)
        swallowedKeys.formIntersection(keyboard.keysDown)
        note("resync -> \(events)")
        try check(events)
    }

    private mutating func check(_ events: [ShortcutMatcher.Event]) throws(Violation) {
        for event in events {
            switch event {
            case let .pressed(action, time):
                try check(served[action] != nil, "\(action) was pressed and has no trigger")
                try check(openPresses.insert(action).inserted, "\(action) was pressed twice")
                try checkTime(time, of: action)
                tally.presses[served[action]!.shape, default: 0] += 1
            case let .released(action, time):
                try check(openPresses.remove(action) != nil, "\(action) was released and was not pressed")
                try checkTime(time, of: action)
            case let .abandoned(action):
                try check(openPresses.remove(action) != nil, "\(action) was abandoned and was not pressed")
                tally.abandons += 1
            }
        }
    }

    private mutating func checkTime(_ time: TimeInterval, of action: ShortcutAction) throws(Violation) {
        try check(time >= lastEventTime[action, default: 0], "the time of \(action) went backward")
        try check(time <= now, "the time of \(action) is in the future")
        lastEventTime[action] = time
    }

    private mutating func checkSwallow(_ output: ShortcutMatcher.Output, _ kind: InputEvent.Kind) throws(Violation) {
        switch kind {
        case let .keyDown(key, isRepeat: false):
            let pressedKeyedChord = output.events.contains { event in
                if case let .pressed(action, _) = event { served[action]?.chordKey == key } else { false }
            }
            try check(output.swallow == pressedKeyedChord, "a key-down is swallowed exactly when it presses a keyed chord on its key")
            if output.swallow {
                swallowedKeys.insert(key)
                tally.swallows += 1
            } else {
                swallowedKeys.remove(key)
            }
        case let .keyDown(key, isRepeat: true):
            try check(output.swallow == swallowedKeys.contains(key), "a repeat is swallowed exactly when its key-down was")
        case let .keyUp(key):
            try check(output.swallow == (swallowedKeys.remove(key) != nil), "a key-up is swallowed exactly when its key-down was")
        case .mediaKeyDown, .modifierDown, .modifierUp, .mouseDown:
            try check(!output.swallow, "only a key event is swallowed")
        }
    }

    private func checkDeadline() throws(Violation) {
        try check(matcher.nextDeadline.map { $0 > now } ?? true, "a deadline that has passed is still pending")
    }

    private func check(_ condition: Bool, _ message: String) throws(Violation) {
        if !condition { throw Violation(message: message) }
    }

    private mutating func note(_ entry: @autoclosure () -> String) {
        if keepsLog { log.append("\(now) \(entry())") }
    }

    private func isDown(_ input: Input) -> Bool {
        switch input {
        case let .modifier(modifier): keyboard.modifiersDown.contains(modifier)
        case let .key(key): keyboard.keysDown.contains(key)
        }
    }

    private mutating func chance(_ probability: Double) -> Bool {
        Double.random(in: 0 ..< 1, using: &random) < probability
    }

    private mutating func pick<Element>(_ elements: [Element]) -> Element {
        elements.randomElement(using: &random)!
    }
}

private struct SplitMix64: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

private func key(_ code: Int) -> KeyCode {
    KeyCode(rawValue: UInt16(code))!
}
