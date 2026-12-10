import Foundation
import KeyboardShortcuts
import Shared
import Synchronization

struct HotKey {
    var isRegistered: @MainActor () -> Bool
    var unregister: @MainActor () -> Void
}

typealias RegisterHotKey = @MainActor (
    _ carbonKeyCode: Int,
    _ carbonModifiers: Int,
    _ onKeyDown: @escaping @MainActor () -> Void,
    _ onKeyUp: @escaping @MainActor () -> Void
) -> HotKey?

typealias ServeEventTap = @MainActor (_ triggers: [ShortcutAction: ShortcutTrigger], _ accessibilityGranted: Bool) -> Void

@MainActor
final class LiveShortcutEngine {
    static let shared = LiveShortcutEngine(registerHotKey: HotKey.register) { emit in
        let host = EventTapHost(emit: emit)
        return { host.serve($0, accessibilityGranted: $1) }
    }

    private struct HotKeySlot {
        let trigger: ShortcutTrigger
        let hotKey: HotKey
        var isDown = false
    }

    private let output: EventOutput
    private let registerHotKey: RegisterHotKey
    private let serveEventTap: ServeEventTap
    private var hotKeys: [ShortcutAction: HotKeySlot] = [:]

    init(
        registerHotKey: @escaping RegisterHotKey,
        makeEventTap: (_ emit: @escaping @Sendable ([ShortcutMatcher.Event]) -> Void) -> ServeEventTap
    ) {
        let output = EventOutput()
        self.output = output
        self.registerHotKey = registerHotKey
        serveEventTap = makeEventTap { events in
            let boot = Date(timeIntervalSinceNow: -InputEvent.now)
            for event in events {
                switch event {
                case let .pressed(action, time): output.yield(.pressed(action, at: boot.addingTimeInterval(time)))
                case let .released(action, time): output.yield(.released(action, at: boot.addingTimeInterval(time)))
                case let .abandoned(action): output.yield(.abandoned(action))
                }
            }
        }
    }

    func events() -> AsyncStream<ShortcutEvent> {
        output.makeStream()
    }

    func serve(_ triggers: [ShortcutAction: ShortcutTrigger], accessibilityGranted: Bool) {
        serveEventTap(triggers.filter { $0.value.route == .eventTap }, accessibilityGranted)

        for (action, slot) in hotKeys where slot.trigger != triggers[action] || !slot.hotKey.isRegistered() {
            slot.hotKey.unregister()
            hotKeys[action] = nil
            if slot.isDown { output.yield(.abandoned(action)) }
        }
        // The system refuses a hot key that this process already holds, so every removal comes before the first registration.
        for (action, trigger) in triggers where hotKeys[action] == nil {
            guard case let .hotKey(keyCode, modifiers) = trigger.route else { continue }
            let hotKey = registerHotKey(
                keyCode,
                modifiers,
                { [weak self] in self?.hotKeyDown(action) },
                { [weak self] in self?.hotKeyUp(action) }
            )
            hotKeys[action] = hotKey.map { HotKeySlot(trigger: trigger, hotKey: $0) }
        }
    }

    private func hotKeyDown(_ action: ShortcutAction) {
        guard let slot = hotKeys[action] else { return }
        let now = Date()
        if slot.isDown { output.yield(.released(action, at: now)) }
        hotKeys[action]?.isDown = true
        output.yield(.pressed(action, at: now))
    }

    private func hotKeyUp(_ action: ShortcutAction) {
        guard hotKeys[action]?.isDown == true else { return }
        hotKeys[action]?.isDown = false
        output.yield(.released(action, at: Date()))
    }
}

private final class EventOutput: Sendable {
    private let continuation = Mutex<AsyncStream<ShortcutEvent>.Continuation?>(nil)

    func makeStream() -> AsyncStream<ShortcutEvent> {
        let (stream, continuation) = AsyncStream.makeStream(of: ShortcutEvent.self)
        self.continuation.withLock {
            $0?.finish()
            $0 = continuation
        }
        return stream
    }

    func yield(_ event: ShortcutEvent) {
        continuation.withLock { _ = $0?.yield(event) }
    }
}

extension HotKey {
    @MainActor
    static func register(
        carbonKeyCode: Int,
        carbonModifiers: Int,
        onKeyDown: @escaping @MainActor () -> Void,
        onKeyUp: @escaping @MainActor () -> Void
    ) -> HotKey? {
        // The system delivers hot key events on the main thread.
        KeyboardShortcuts.registerHotKey(
            KeyboardShortcuts.Shortcut(carbonKeyCode: carbonKeyCode, carbonModifiers: carbonModifiers),
            onKeyDown: { MainActor.assumeIsolated(onKeyDown) },
            onKeyUp: { MainActor.assumeIsolated(onKeyUp) }
        )
        .map { registration in
            HotKey(isRegistered: { registration.isRegistered }, unregister: { registration.unregister() })
        }
    }
}
