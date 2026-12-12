import Foundation
import Shared

extension ShortcutTrigger {
    static let doubleTapInterval: TimeInterval = 0.4
}

struct ShortcutMatcher {
    enum Event: Equatable, Sendable {
        case pressed(ShortcutAction, at: TimeInterval)
        case released(ShortcutAction, at: TimeInterval)
        case abandoned(ShortcutAction)
    }

    struct Output: Equatable, Sendable {
        var events: [Event]
        var swallow: Bool
    }

    private let settleWindow: TimeInterval
    private let chordWindow: TimeInterval
    private let doubleTapInterval: TimeInterval

    private var slots: [ShortcutAction: Slot] = [:]
    private var held = HeldModifiers()
    private var swallowedKeys: Set<KeyCode> = []

    init(settleWindow: TimeInterval = 0.15, chordWindow: TimeInterval = 1.0, doubleTapInterval: TimeInterval = ShortcutTrigger.doubleTapInterval) {
        self.settleWindow = settleWindow
        self.chordWindow = chordWindow
        self.doubleTapInterval = doubleTapInterval
    }

    mutating func setTriggers(_ triggers: [ShortcutAction: ShortcutTrigger]) -> [Event] {
        var events: [Event] = []
        for action in ShortcutAction.allCases {
            let wanted = triggers[action].map(Slot.init)
            if let wanted, slots[action]?.atRest == wanted { continue }
            if slots[action]?.isEngaged == true { events.append(.abandoned(action)) }
            slots[action] = wanted
        }
        return events
    }

    mutating func handle(_ event: InputEvent) -> Output {
        var events = advance(to: event.time)
        switch event.kind {
        case .modifierDown, .modifierUp: held = event.flags
        case .keyDown, .keyUp, .mediaKeyDown, .mouseDown: break
        }
        events += eachSlot { [held, chordWindow, doubleTapInterval] in
            $0.handle(event, held: held, chordWindow: chordWindow, doubleTapInterval: doubleTapInterval)
        }
        events += advance(to: event.time)
        return Output(events: events, swallow: swallows(event))
    }

    mutating func advance(to time: TimeInterval) -> [Event] {
        eachSlot { [settleWindow] in $0.settle(at: time, window: settleWindow) }
    }

    mutating func resync(held: HeldModifiers, isKeyDown: (KeyCode) -> Bool, at time: TimeInterval) -> [Event] {
        self.held = held
        swallowedKeys = swallowedKeys.filter(isKeyDown)
        return eachSlot { $0.resync(held: held, isKeyDown: isKeyDown, at: time) }
    }

    var nextDeadline: TimeInterval? {
        slots.values.compactMap(\.settlingSince).min().map { $0 + settleWindow }
    }

    var holdsSwallowedKey: Bool {
        !swallowedKeys.isEmpty
    }

    var isEngaged: Bool {
        slots.values.contains(where: \.isEngaged)
    }

    /// A listen-only tap cannot drop a key-down, so the front app owns that key's release.
    mutating func keyPassedThrough(_ key: KeyCode) {
        swallowedKeys.remove(key)
    }

    var canSwallow: Bool {
        slots.values.contains { $0.chordKey != nil }
    }

    var wantsMouseDown: Bool {
        slots.values.contains(where: \.joinsOnMouseDown)
    }

    private mutating func eachSlot(_ step: (inout Slot) -> [Edge]) -> [Event] {
        var events: [Event] = []
        for action in ShortcutAction.allCases {
            guard var slot = slots[action] else { continue }
            events += step(&slot).map { $0.event(for: action) }
            slots[action] = slot
        }
        return events
    }

    private mutating func swallows(_ event: InputEvent) -> Bool {
        switch event.kind {
        case let .keyDown(key, isRepeat: false):
            if slots.values.contains(where: { $0.chordKey == key && $0.isEngaged }) {
                swallowedKeys.insert(key)
            } else {
                swallowedKeys.remove(key)
            }
            return swallowedKeys.contains(key)
        case let .keyDown(key, isRepeat: true):
            return swallowedKeys.contains(key)
        case let .keyUp(key):
            return swallowedKeys.remove(key) != nil
        case .mediaKeyDown, .modifierDown, .modifierUp, .mouseDown:
            return false
        }
    }
}

private enum Edge {
    case pressed(at: TimeInterval)
    case released(at: TimeInterval)
    case abandoned

    func event(for action: ShortcutAction) -> ShortcutMatcher.Event {
        switch self {
        case let .pressed(time): .pressed(action, at: time)
        case let .released(time): .released(action, at: time)
        case .abandoned: .abandoned(action)
        }
    }
}

private enum Slot: Equatable {
    case keyed(KeyedChord)
    case modifierOnly(ModifierChord)
    case doubleTap(DoubleTap)

    init(_ trigger: ShortcutTrigger) {
        switch trigger {
        case let .chord(chord):
            if let key = chord.key {
                self = .keyed(KeyedChord(key: key, modifiers: chord.modifiers))
            } else {
                self = .modifierOnly(ModifierChord(modifiers: chord.modifiers))
            }
        case let .doubleTap(.key(key)):
            self = .doubleTap(DoubleTap(target: .key(key)))
        case let .doubleTap(modifier):
            self = .doubleTap(DoubleTap(target: .modifier(modifier.chord.modifiers)))
        }
    }

    var atRest: Slot {
        switch self {
        case let .keyed(chord): .keyed(KeyedChord(key: chord.key, modifiers: chord.modifiers))
        case let .modifierOnly(chord): .modifierOnly(ModifierChord(modifiers: chord.modifiers))
        case let .doubleTap(tap): .doubleTap(DoubleTap(target: tap.target))
        }
    }

    var isEngaged: Bool {
        switch self {
        case let .keyed(chord): chord.state == .down
        case let .modifierOnly(chord): if case .held = chord.state { true } else { false }
        case let .doubleTap(tap): tap.state == .secondDown
        }
    }

    var settlingSince: TimeInterval? {
        if case let .modifierOnly(chord) = self, case let .settling(since) = chord.state { since } else { nil }
    }

    var chordKey: KeyCode? {
        if case let .keyed(chord) = self { chord.key } else { nil }
    }

    var joinsOnMouseDown: Bool {
        if case let .modifierOnly(chord) = self { chord.joinsOnMouseDown } else { false }
    }

    mutating func handle(_ event: InputEvent, held: HeldModifiers, chordWindow: TimeInterval, doubleTapInterval: TimeInterval) -> [Edge] {
        switch self {
        case var .keyed(chord):
            defer { self = .keyed(chord) }
            return chord.handle(event, held: held)
        case var .modifierOnly(chord):
            defer { self = .modifierOnly(chord) }
            return chord.handle(event, held: held, chordWindow: chordWindow)
        case var .doubleTap(tap):
            defer { self = .doubleTap(tap) }
            return tap.handle(event, held: held, interval: doubleTapInterval)
        }
    }

    mutating func settle(at time: TimeInterval, window: TimeInterval) -> [Edge] {
        guard case var .modifierOnly(chord) = self else { return [] }
        defer { self = .modifierOnly(chord) }
        return chord.settle(at: time, window: window)
    }

    mutating func resync(held: HeldModifiers, isKeyDown: (KeyCode) -> Bool, at time: TimeInterval) -> [Edge] {
        switch self {
        case var .keyed(chord):
            defer { self = .keyed(chord) }
            return chord.resync(held: held, isKeyDown: isKeyDown, at: time)
        case var .modifierOnly(chord):
            defer { self = .modifierOnly(chord) }
            return chord.resync(held: held, at: time)
        case var .doubleTap(tap):
            defer { self = .doubleTap(tap) }
            return tap.resync(held: held, isKeyDown: isKeyDown, at: time)
        }
    }
}

private struct KeyedChord: Equatable {
    enum State: Equatable {
        case up
        case down
    }

    let key: KeyCode
    let modifiers: ModifierSet
    var state = State.up

    mutating func handle(_ event: InputEvent, held: HeldModifiers) -> [Edge] {
        switch (event.kind, state) {
        case (.keyDown(key, isRepeat: false), _):
            let missedRelease: [Edge] = state == .down ? [.released(at: event.time)] : []
            guard event.modifiers(pressing: key, tracked: held).matches(modifiers) else {
                state = .up
                return missedRelease
            }
            state = .down
            return missedRelease + [.pressed(at: event.time)]
        case (.keyUp(key), .down):
            state = .up
            return [.released(at: event.time)]
        case (.modifierDown, .down), (.modifierUp, .down):
            guard !held.stillHolds(modifiers) else { return [] }
            state = .up
            return [.released(at: event.time)]
        default:
            return []
        }
    }

    mutating func resync(held: HeldModifiers, isKeyDown: (KeyCode) -> Bool, at time: TimeInterval) -> [Edge] {
        guard state == .down, !(isKeyDown(key) && held.stillHolds(modifiers)) else { return [] }
        state = .up
        return [.released(at: time)]
    }
}

private struct ModifierChord: Equatable {
    enum State: Equatable {
        case up
        case settling(since: TimeInterval)
        case held(since: TimeInterval)
        case spent
    }

    private enum Signal {
        case completed
        case lifted
        case joined
    }

    let modifiers: ModifierSet
    var state = State.up

    var joinsOnMouseDown: Bool { modifiers != ModifierSet(function: true) }

    mutating func handle(_ event: InputEvent, held: HeldModifiers, chordWindow: TimeInterval) -> [Edge] {
        switch (state, signal(event, held: held)) {
        case (.up, .completed):
            state = .settling(since: event.time)
            return []
        case let (.settling(since), .lifted):
            state = .up
            return [.pressed(at: since), .released(at: event.time)]
        case (.settling, .joined):
            state = .spent
            return []
        case (.held, .lifted):
            state = .up
            return [.released(at: event.time)]
        case let (.held(since), .joined) where event.time <= since + chordWindow:
            state = .spent
            return [.abandoned]
        case (.spent, .lifted):
            state = .up
            return []
        default:
            return []
        }
    }

    mutating func settle(at time: TimeInterval, window: TimeInterval) -> [Edge] {
        guard case let .settling(since) = state, time >= since + window else { return [] }
        state = .held(since: since)
        return [.pressed(at: since)]
    }

    mutating func resync(held: HeldModifiers, at time: TimeInterval) -> [Edge] {
        switch state {
        case .settling:
            state = .up
            return []
        case .held where !held.stillHolds(modifiers):
            state = .up
            return [.released(at: time)]
        case .spent where !held.stillHolds(modifiers):
            state = .up
            return []
        case .up, .held, .spent:
            return []
        }
    }

    private func signal(_ event: InputEvent, held: HeldModifiers) -> Signal? {
        switch event.kind {
        case .modifierDown:
            if held.matches(modifiers) { .completed } else if held.stillHolds(modifiers) { .joined } else { .lifted }
        case .modifierUp:
            held.stillHolds(modifiers) ? nil : .lifted
        case .keyDown(_, isRepeat: false), .mediaKeyDown(isRepeat: false):
            .joined
        case .mouseDown:
            joinsOnMouseDown ? .joined : nil
        case .keyDown(_, isRepeat: true), .keyUp, .mediaKeyDown(isRepeat: true):
            nil
        }
    }
}

private struct DoubleTap: Equatable {
    enum Target: Equatable {
        case key(KeyCode)
        case modifier(ModifierSet)
    }

    enum State: Equatable {
        case idle
        case firstDown
        case firstUp(at: TimeInterval)
        case secondDown
    }

    private enum Signal {
        case down
        case up
        case interruption
    }

    let target: Target
    var state = State.idle

    mutating func handle(_ event: InputEvent, held: HeldModifiers, interval: TimeInterval) -> [Edge] {
        var edges: [Edge] = []
        for signal in signals(event, held: held) {
            switch (state, signal) {
            case (.idle, .down):
                state = .firstDown
            case (.firstDown, .up):
                state = .firstUp(at: event.time)
            case let (.firstUp(releasedAt), .down):
                if event.time - releasedAt <= interval {
                    state = .secondDown
                    edges.append(.pressed(at: event.time))
                } else {
                    state = .firstDown
                }
            case (.secondDown, .up):
                state = .idle
                edges.append(.released(at: event.time))
            case (.secondDown, .interruption):
                break
            case (_, .interruption):
                state = .idle
            default:
                break
            }
        }
        return edges
    }

    mutating func resync(held: HeldModifiers, isKeyDown: (KeyCode) -> Bool, at time: TimeInterval) -> [Edge] {
        let wasPressed = state == .secondDown
        let isDown = switch target {
        case let .key(key): isKeyDown(key)
        case let .modifier(modifier): held.stillHolds(modifier)
        }
        if wasPressed, isDown { return [] }
        state = .idle
        return wasPressed ? [.released(at: time)] : []
    }

    private func signals(_ event: InputEvent, held: HeldModifiers) -> [Signal] {
        switch (target, event.kind) {
        case let (.modifier(modifier), .modifierDown):
            if held.matches(modifier) { return [.down] }
            return held.stillHolds(modifier) ? [.interruption] : [.up, .interruption]
        case let (.modifier(modifier), .modifierUp):
            return held.stillHolds(modifier) ? [] : [.up]
        case let (.key(key), .keyDown(pressed, isRepeat)):
            if pressed != key { return [.interruption] }
            if isRepeat { return [] }
            return event.modifiers(pressing: key, tracked: held).matches(ModifierSet()) ? [.down] : [.interruption]
        case let (.key(key), .keyUp(released)):
            return released == key ? [.up] : []
        case (.modifier, .keyDown), (.key, .modifierDown), (_, .mediaKeyDown):
            return [.interruption]
        case (.modifier, .keyUp), (.key, .modifierUp), (_, .mouseDown):
            return []
        }
    }
}

private extension InputEvent {
    func modifiers(pressing key: KeyCode, tracked: HeldModifiers) -> HeldModifiers {
        var modifiers = flags
        modifiers.function = tracked.function && !key.isFnFlagged
        return modifiers
    }
}
