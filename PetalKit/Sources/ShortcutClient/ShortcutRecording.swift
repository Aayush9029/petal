import Carbon.HIToolbox
import Foundation
import Shared

struct ShortcutRecording: Equatable, Sendable {
    enum Status: Equatable, Sendable {
        case listening(preview: KeyChord?, refusal: Refusal?)
        case recorded(ShortcutTrigger)
        case cancelled
        case tabbedAway
    }

    enum Refusal: Equatable, Sendable {
        case needsModifier
        case bothSides
        case keyTaken
    }

    private enum Attempt: Equatable {
        case none
        case modifiers
        case key(KeyCode)
        case tapped(SingleKey, releasedAt: TimeInterval)
        case spent
    }

    private enum Outcome: Equatable {
        case recorded(ShortcutTrigger)
        case cancelled
        case tabbedAway
    }

    private let action: ShortcutAction
    private let doubleTapInterval: TimeInterval

    private var held = HeldModifiers()
    private var takenKeys: TakenKeys
    private var attempt = Attempt.none
    private var refusal: Refusal?
    private var outcome: Outcome?

    init(action: ShortcutAction, keysDown: Set<KeyCode>, doubleTapInterval: TimeInterval = ShortcutTrigger.doubleTapInterval) {
        self.action = action
        self.doubleTapInterval = doubleTapInterval
        takenKeys = TakenKeys(keysDown: keysDown)
    }

    var status: Status {
        switch outcome {
        case let .recorded(trigger): .recorded(trigger)
        case .cancelled: .cancelled
        case .tabbedAway: .tabbedAway
        case nil: .listening(preview: preview, refusal: refusal)
        }
    }

    var nextDeadline: TimeInterval? {
        guard outcome == nil, case let .tapped(_, releasedAt) = attempt else { return nil }
        return releasedAt + doubleTapInterval
    }

    mutating func observe(keysDown: Set<KeyCode>) {
        guard outcome == nil else { return }
        if takenKeys.read(keysDown), isPressingWithoutKey { refuse(.keyTaken) }
    }

    mutating func handle(_ event: InputEvent, keysDown: Set<KeyCode>) {
        guard outcome == nil else { return }
        takenKeys.note(event.kind)
        observe(keysDown: keysDown)
        if let nextDeadline, event.time > nextDeadline { settleTap() }
        guard outcome == nil else { return }
        let heldBefore = held
        switch event.kind {
        case let .keyDown(key, isRepeat: false):
            press(key, flags: event.flags)
        case let .keyUp(key):
            if attempt == .key(key) { attempt = .tapped(.key(key), releasedAt: event.time) }
        case .modifierDown:
            held = event.flags
            pressModifier()
        case .modifierUp:
            held = event.flags
            releaseModifier(from: heldBefore, at: event.time)
        case let .keyDown(key, isRepeat: true):
            if attempt != .key(key) { ruleOutDoubleTap() }
        case .mediaKeyDown:
            refuse(.keyTaken)
        case .mouseDown:
            break
        }
    }

    mutating func advance(to time: TimeInterval, keysDown: Set<KeyCode>) {
        guard outcome == nil else { return }
        observe(keysDown: keysDown)
        if let nextDeadline, time >= nextDeadline { settleTap() }
    }

    private var preview: KeyChord? {
        switch attempt {
        case .none, .spent: nil
        case .modifiers: KeyChord(modifiers: held.keyedModifiers, key: nil)
        case let .key(key): KeyChord(modifiers: ModifierSet(), key: key)
        case let .tapped(first, _): first.chord
        }
    }

    private mutating func press(_ key: KeyCode, flags: HeldModifiers) {
        refusal = nil
        var modifiers = flags.keyedModifiers
        modifiers.function = held.function
        let chord = KeyChord(modifiers: modifiers, key: key)
        let isAlone = chord.modifiers == ModifierSet()

        if isAlone, key == .escape {
            outcome = .cancelled
            return
        }
        if key == .tab, !chord.modifiers.hasModifierOtherThanShift {
            outcome = .tabbedAway
            return
        }
        if isAlone, case let .tapped(first, _) = attempt, first == .key(key) {
            return finish(.doubleTap(first))
        }
        settleTap()
        guard outcome == nil else { return }
        if isAlone {
            attempt = .key(key)
        } else {
            finish(.chord(chord))
        }
    }

    private mutating func pressModifier() {
        if attempt == .spent { return }
        refusal = nil
        switch attempt {
        case let .tapped(first, _) where held.single == first:
            finish(.doubleTap(first))
        case .tapped:
            settleTap()
            if outcome == nil { attempt = .modifiers }
        case .none, .modifiers:
            attempt = .modifiers
        case .key:
            ruleOutDoubleTap()
        case .spent:
            break
        }
    }

    private mutating func releaseModifier(from heldBefore: HeldModifiers, at time: TimeInterval) {
        if attempt == .spent, held == HeldModifiers() { attempt = .none }
        guard attempt == .modifiers else { return }
        if let single = heldBefore.single {
            attempt = .tapped(single, releasedAt: time)
        } else if let modifiers = heldBefore.exactModifiers {
            if let chord = KeyChord(modifiers: modifiers, key: nil) { finish(.chord(chord)) }
        } else {
            refuse(.bothSides)
        }
    }

    private mutating func ruleOutDoubleTap() {
        switch attempt {
        case let .key(key): finish(.chord(KeyChord(modifiers: ModifierSet(), key: key)))
        case .tapped: settleTap()
        case .modifiers: attempt = .none
        case .none, .spent: break
        }
    }

    private mutating func settleTap() {
        guard case let .tapped(first, _) = attempt else { return }
        finish(.chord(first.chord))
    }

    /// Modifiers held with no key, or one tapped and waiting for its second press. Only such a press can be refused for a
    /// key that another app took, as that key may have been the key of the user's chord.
    private var isPressingWithoutKey: Bool {
        switch attempt {
        case .none, .spent: held != HeldModifiers()
        case .modifiers: true
        case let .tapped(first, _): first.chord.key == nil
        case .key: false
        }
    }

    private mutating func finish(_ trigger: ShortcutTrigger) {
        if !trigger.hasKey, takenKeys.isAnyDown {
            refuse(.keyTaken)
        } else if action.accepts(trigger) {
            attempt = .none
            outcome = .recorded(trigger)
        } else {
            refuse(.needsModifier)
        }
    }

    private mutating func refuse(_ reason: Refusal) {
        attempt = held == HeldModifiers() ? .none : .spent
        refusal = reason
    }
}

/// Keys that went down with no key-down reaching the recorder, found by comparing the key events with readings of the
/// keyboard's key state. A reading can show a change some time after its event, so each key counts the changes that its
/// events told and no reading has shown yet.
private struct TakenKeys: Equatable, Sendable {
    private struct Key: Equatable, Sendable {
        var isDown = false
        var unshown = 0
    }

    /// A key that is up per its events and owes no change has no entry.
    private var keys: [KeyCode: Key]
    private var shown: Set<KeyCode>

    init(keysDown: Set<KeyCode>) {
        keys = Dictionary(uniqueKeysWithValues: keysDown.map { ($0, Key(isDown: true)) })
        shown = keysDown
    }

    var isAnyDown: Bool { shown.contains(where: isTaken) }

    mutating func note(_ event: InputEvent.Kind) {
        switch event {
        case let .keyDown(key, isRepeat: false) where isTaken(key):
            keys[key] = Key(isDown: true)
        case let .keyDown(key, isRepeat: false):
            var entry = keys[key, default: Key()]
            // Down already: its key-up never arrived, and the key state may still show the key go up and down again.
            entry.unshown += entry.isDown ? 2 : 1
            entry.isDown = true
            keys[key] = entry
        case let .keyUp(key) where keys[key]?.isDown == true:
            keys[key]?.isDown = false
            keys[key]?.unshown += 1
        default:
            break
        }
    }

    /// Returns whether a taken key came up.
    mutating func read(_ keysDown: Set<KeyCode>) -> Bool {
        var takenKeyCameUp = false
        for key in shown.symmetricDifference(keysDown) {
            var entry = keys[key, default: Key()]
            if entry.unshown > 0 {
                entry.unshown -= 1
            } else if !keysDown.contains(key) {
                takenKeyCameUp = takenKeyCameUp || !entry.isDown
                entry.isDown = false
            }
            keys[key] = entry == Key() ? nil : entry
        }
        shown = keysDown
        return takenKeyCameUp
    }

    private func isTaken(_ key: KeyCode) -> Bool {
        shown.contains(key) && keys[key] == nil
    }
}

private extension ShortcutTrigger {
    var hasKey: Bool {
        switch self {
        case let .chord(chord): chord.key != nil
        case let .doubleTap(single): single.chord.key != nil
        }
    }
}

private extension KeyCode {
    static let escape = KeyCode(rawValue: UInt16(kVK_Escape))!
    static let tab = KeyCode(rawValue: UInt16(kVK_Tab))!
}

private extension HeldModifiers {
    var keyedModifiers: ModifierSet {
        modifierSet { $0 == .right ? .right : .either }
    }

    var exactModifiers: ModifierSet? {
        guard ![control, option, shift, command].contains(where: { $0.isSuperset(of: [.left, .right]) }) else { return nil }
        return modifierSet { $0.keys[0] }
    }

    var single: SingleKey? {
        let groups = [(SidedModifier.control, control), (.option, option), (.shift, shift), (.command, command)]
        let keys = groups.flatMap { group, sides in sides.keys.map { SingleKey.modifier(group, $0) } } + (function ? [.function] : [])
        return keys.count == 1 ? keys[0] : nil
    }

    private func modifierSet(_ side: (Sides) -> ModifierSide) -> ModifierSet {
        func stored(_ sides: Sides) -> ModifierSide? { sides.isEmpty ? nil : side(sides) }
        return ModifierSet(
            control: stored(control), option: stored(option), shift: stored(shift), command: stored(command), function: function
        )
    }
}

private extension HeldModifiers.Sides {
    var keys: [ModifierSide] {
        (contains(.left) ? [.left] : []) + (contains(.right) ? [.right] : []) + (contains(.unsided) ? [.either] : [])
    }
}
