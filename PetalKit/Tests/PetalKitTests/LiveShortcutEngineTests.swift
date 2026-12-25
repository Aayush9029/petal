import Carbon.HIToolbox
import Foundation
import Shared
@testable import ShortcutClient
import Testing

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct LiveShortcutEngineTests {
    private let system = FakeSystem()
    private let engine: LiveShortcutEngine

    private static let optionSpace = ShortcutTrigger.chord(KeyChord(modifiers: ModifierSet(option: .either), key: KeyCode(rawValue: UInt16(kVK_Space))!))
    private static let commandF5 = ShortcutTrigger.chord(KeyChord(modifiers: ModifierSet(command: .either), key: KeyCode(rawValue: UInt16(kVK_F5))!))
    private static let fn = ShortcutTrigger.chord(KeyChord(modifiers: ModifierSet(function: true), key: nil)!)
    private static let optionSpaceKeys = HotKeyCombo(keyCode: kVK_Space, modifiers: optionKey)
    private static let commandF5Keys = HotKeyCombo(keyCode: kVK_F5, modifiers: cmdKey)

    init() {
        engine = LiveShortcutEngine(registerHotKey: system.register, makeEventTap: system.makeEventTap)
    }

    @Test
    func `hot keys register without Accessibility, retry after refusal, ignore redundant serves, and report ordered dates`() async {
        system.refusesHotKeys = true
        engine.serve([.dictate: Self.optionSpace], accessibilityGranted: false)
        #expect(system.registered == [])

        system.refusesHotKeys = false
        let start = Date()
        let events = await reported {
            engine.serve([.dictate: Self.optionSpace], accessibilityGranted: false)
            system.keyDown(Self.optionSpaceKeys)
            engine.serve([.dictate: Self.optionSpace], accessibilityGranted: false)
            system.keyUp(Self.optionSpaceKeys)
        }

        #expect(system.registered == [Self.optionSpaceKeys])
        #expect(system.journal.filter { if case .register = $0 { true } else { false } }.count == 1)
        #expect(events.map(Edge.init) == [.pressed, .released])
        #expect(events.compactMap(\.time) == events.compactMap(\.time).sorted())
        #expect(events.compactMap(\.time).allSatisfy { start <= $0 && $0 <= Date() })
    }

    @Test
    func `changing or removing a hot key unregisters it and abandons any held press`() async {
        let events = await reported {
            engine.serve([.dictate: Self.optionSpace], accessibilityGranted: true)
            system.keyDown(Self.optionSpaceKeys)
            engine.serve([.dictate: Self.commandF5], accessibilityGranted: true)
            system.keyDown(Self.optionSpaceKeys)
            system.keyDown(Self.commandF5Keys)
            engine.serve([:], accessibilityGranted: true)
        }

        #expect(system.registered == [])
        #expect(events.map(Edge.init) == [.pressed, .abandoned, .pressed, .abandoned])
    }

    @Test
    func `unmatched key-ups are ignored and a second key-down ends the first press`() async {
        let events = await reported {
            engine.serve([.dictate: Self.optionSpace], accessibilityGranted: true)
            system.keyUp(Self.optionSpaceKeys)
            system.keyDown(Self.optionSpaceKeys)
            system.keyDown(Self.optionSpaceKeys)
            system.keyUp(Self.optionSpaceKeys)
            system.keyUp(Self.optionSpaceKeys)
        }

        #expect(events.map(Edge.init) == [.pressed, .released, .pressed, .released])
    }

    @Test
    func `a hot key that the system dropped is abandoned and registered again on the next serve`() async {
        let events = await reported {
            engine.serve([.dictate: Self.optionSpace], accessibilityGranted: true)
            system.keyDown(Self.optionSpaceKeys)
            system.dropHotKeys()
            engine.serve([.dictate: Self.optionSpace], accessibilityGranted: true)
            system.keyDown(Self.optionSpaceKeys)
        }

        #expect(system.registered == [Self.optionSpaceKeys])
        #expect(events.map(Edge.init) == [.pressed, .abandoned, .pressed])
    }

    @Test
    func `triggers moving between event tap and hot key leave the old route first and abandon held presses`() async {
        engine.serve([.dictate: Self.fn], accessibilityGranted: false)
        engine.serve([.dictate: Self.fn], accessibilityGranted: true)
        engine.serve([.dictate: Self.optionSpace], accessibilityGranted: true)
        #expect(system.journal == [.tap([.dictate: Self.fn], false), .tap([.dictate: Self.fn], true), .tap([:], true), .register(Self.optionSpaceKeys)])

        let events = await reported {
            system.keyDown(Self.optionSpaceKeys)
            engine.serve([.dictate: Self.fn], accessibilityGranted: true)
        }

        #expect(system.registered == [])
        #expect(system.journal.last == .unregister(Self.optionSpaceKeys))
        #expect(events.map(Edge.init) == [.pressed, .abandoned])
    }

    @Test
    func `tap events convert uptime to dates on the shared stream, and hot key presses abandon held tap presses first`() async throws {
        let emit = try #require(system.emit)
        let wall = Date()
        let uptime = InputEvent.now
        let events = await reported {
            engine.serve([.dictate: Self.optionSpace], accessibilityGranted: true)
            emit([.pressed(.dictate, at: uptime - 2), .released(.dictate, at: uptime - 1.75)])
            emit([.pressed(.dictate, at: uptime - 1)])
            system.keyDown(Self.optionSpaceKeys)
            emit([.abandoned(.dictate)])
            system.keyUp(Self.optionSpaceKeys)
        }

        #expect(events.map(Edge.init) == [.pressed, .released, .pressed, .abandoned, .pressed, .released])
        let times = events.compactMap(\.time)
        try #require(times.count == 5)
        #expect(abs(times[1].timeIntervalSince(times[0]) - 0.25) < 0.000_001)
        #expect(abs(times[0].timeIntervalSince(wall) + 2) < 0.1)
    }

    @Test
    func `cross-thread tap events preserve order and a new events call finishes the previous stream`() async throws {
        let emit = try #require(system.emit)
        let first = engine.events()
        let second = engine.events()
        var fromFirst: [ShortcutEvent] = []
        for await event in first { fromFirst.append(event) }
        #expect(fromFirst == [])

        await Task.detached {
            for step in 0..<100 {
                emit([.pressed(.dictate, at: TimeInterval(step)), .released(.dictate, at: TimeInterval(step))])
            }
        }.value
        _ = engine.events()

        var edges: [Edge] = []
        for await event in second { edges.append(Edge(event)) }
        #expect(edges == Array(repeating: [Edge.pressed, .released], count: 100).flatMap(\.self))
    }

    private func reported(during body: () -> Void) async -> [ShortcutEvent] {
        let stream = engine.events()
        body()
        _ = engine.events()
        var events: [ShortcutEvent] = []
        for await event in stream { events.append(event) }
        return events
    }
}

private enum Edge: Equatable {
    case pressed, released, abandoned

    init(_ event: ShortcutEvent) {
        switch event {
        case .pressed: self = .pressed
        case .released: self = .released
        case .abandoned: self = .abandoned
        }
    }
}

private extension ShortcutEvent {
    var time: Date? {
        switch self {
        case let .pressed(_, time), let .released(_, time): time
        case .abandoned: nil
        }
    }
}

private struct HotKeyCombo: Hashable {
    var keyCode: Int
    var modifiers: Int
}

@MainActor
private final class FakeSystem {
    enum Call: Equatable {
        case tap([ShortcutAction: ShortcutTrigger], Bool)
        case register(HotKeyCombo)
        case unregister(HotKeyCombo)
    }

    private struct Registration {
        var combo: HotKeyCombo
        var onKeyDown: @MainActor () -> Void
        var onKeyUp: @MainActor () -> Void
    }

    var refusesHotKeys = false
    private(set) var journal: [Call] = []
    private(set) var emit: (@Sendable ([ShortcutMatcher.Event]) -> Void)?
    private var registrations: [Int: Registration] = [:]
    private var nextID = 0

    var registered: Set<HotKeyCombo> { Set(registrations.values.map(\.combo)) }

    func register(
        keyCode: Int,
        modifiers: Int,
        onKeyDown: @escaping @MainActor () -> Void,
        onKeyUp: @escaping @MainActor () -> Void
    ) -> HotKey? {
        let combo = HotKeyCombo(keyCode: keyCode, modifiers: modifiers)
        guard !refusesHotKeys, !registered.contains(combo) else { return nil }
        nextID += 1
        let id = nextID
        registrations[id] = Registration(combo: combo, onKeyDown: onKeyDown, onKeyUp: onKeyUp)
        journal.append(.register(combo))
        return HotKey(
            isRegistered: { self.registrations[id] != nil },
            unregister: {
                guard self.registrations.removeValue(forKey: id) != nil else { return }
                self.journal.append(.unregister(combo))
            }
        )
    }

    func makeEventTap(emit: @escaping @Sendable ([ShortcutMatcher.Event]) -> Void) -> ServeEventTap {
        self.emit = emit
        return { self.journal.append(.tap($0, $1)) }
    }

    func keyDown(_ combo: HotKeyCombo) {
        registrations.values.first { $0.combo == combo }?.onKeyDown()
    }

    func keyUp(_ combo: HotKeyCombo) {
        registrations.values.first { $0.combo == combo }?.onKeyUp()
    }

    func dropHotKeys() {
        registrations = [:]
    }
}
