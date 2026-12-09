import Carbon.HIToolbox
import CoreGraphics
import Foundation
import Shared
@testable import ShortcutClient
import Testing

/// A real `EventTapHost` on its real thread. The tap, the keyboard, the clock and the permissions are the test's.
final class EventTapRig: Sendable {
    let system = FakeTapSystem()
    let host: EventTapHost

    init(settleWindow: TimeInterval = 0.02) {
        host = EventTapHost(system: system.system, matcher: ShortcutMatcher(settleWindow: settleWindow), emit: system.record)
    }

    deinit {
        host.serve([:], accessibilityGranted: true)
    }

    var taps: [FakeTapSystem.Tap] { system.read(\.taps) }
    var events: [ShortcutMatcher.Event] { system.read(\.events) }
    var now: TimeInterval { system.read(\.time) }

    func serve(_ trigger: ShortcutTrigger?, accessibilityGranted: Bool = true) {
        host.serve(trigger.map { [.dictate: $0] } ?? [:], accessibilityGranted: accessibilityGranted)
        sync()
    }

    /// Returns when the host has taken everything that was sent to it before, and has converged after it.
    func sync(sourceLocation: SourceLocation = #_sourceLocation) {
        let done = DispatchSemaphore(value: 0)
        host.performStartingThread { [host] _ in
            host.performIfThreadRuns { _ in done.signal() }
        }
        if done.wait(timeout: .now() + 5) != .success {
            Issue.record("the host did not take its work", sourceLocation: sourceLocation)
        }
    }

    @discardableResult
    func press(_ modifier: ModifierKey) -> EventTap.Verdict? { system.deliver { $0.press(modifier, at: $1) } }

    @discardableResult
    func release(_ modifier: ModifierKey) -> EventTap.Verdict? { system.deliver { $0.release(modifier, at: $1) } }

    @discardableResult
    func keyDown(_ code: Int) -> EventTap.Verdict? { system.deliver { $0.press(key(code), at: $1) } }

    @discardableResult
    func keyRepeat(_ code: Int) -> EventTap.Verdict? { system.deliver { $0.autoRepeat(key(code), at: $1) } }

    @discardableResult
    func keyUp(_ code: Int) -> EventTap.Verdict? { system.deliver { $0.release(key(code), at: $1) } }

    @discardableResult
    func mediaKey() -> EventTap.Verdict? { system.deliver { $0.mediaKey(at: $1) } }

    @discardableResult
    func click() -> EventTap.Verdict? { system.deliver { $0.click(at: $1) } }

    func releaseUnseen(_ modifier: ModifierKey) { system.update { _ = $0.keyboard.release(modifier, at: $0.time) } }

    func keyUpUnseen(_ code: Int) { system.update { _ = $0.keyboard.release(key(code), at: $0.time) } }

    /// The system disables the tap and tells it so with the next event.
    func disableTap() {
        disableTapWithoutNotice()
        system.deliver(.tapDisabledByTimeout)
    }

    func disableTapWithoutNotice() {
        system.update { $0.disableLatestTap() }
    }

    /// The system tells the tap that it was disabled, and a `serve` arrives before the tap's thread takes its work again.
    func disableTap(thenServe trigger: ShortcutTrigger) {
        system.update { state in
            state.disableLatestTap()
            state.afterDelivery = { [host] in host.serve([.dictate: trigger], accessibilityGranted: true) }
        }
        system.deliver(.tapDisabledByTimeout)
        sync()
    }

    /// The system disables the tap as soon as it has delivered the press, before a timer of the host can fire.
    func pressThenDisableTapWithoutNotice(_ modifier: ModifierKey) {
        system.update { $0.disablesTapAfterDelivery = true }
        press(modifier)
    }

    /// Returns when the thread that made the latest tap has ended, so the host makes its next tap in a new session.
    func waitForThreadToEnd(sourceLocation: SourceLocation = #_sourceLocation) {
        guard let thread = system.read(\.threads.last) else { return }
        let deadline = Date(timeIntervalSinceNow: 5)
        while !thread.isFinished, Date() < deadline { Thread.sleep(forTimeInterval: 0.001) }
        if !thread.isFinished { Issue.record("the host's thread did not end", sourceLocation: sourceLocation) }
    }

    func wait(
        for what: String,
        sourceLocation: SourceLocation = #_sourceLocation,
        until isTrue: (FakeTapSystem.State) -> Bool
    ) {
        if !system.wait(seconds: 5, until: isTrue) {
            Issue.record("timed out waiting for \(what)", sourceLocation: sourceLocation)
        }
    }
}

final class FakeTapSystem: @unchecked Sendable {
    struct Tap: Equatable, Sendable {
        var options: CGEventTapOptions
        var mask: CGEventMask
        var threadName: String?
        var isEnabled = true
        var isRemoved = false
    }

    struct State {
        var taps: [Tap] = []
        var events: [ShortcutMatcher.Event] = []
        var keyboard = ShortcutKeyboard()
        var time: TimeInterval = 1000
        var isTrusted = true
        var canListen = false
        var makesTaps = true
        var enabledReads = 0
        fileprivate var disablesTapAfterDelivery = false
        fileprivate var afterDelivery: (@Sendable () -> Void)?
        fileprivate var receivers: [Receiver] = []
        fileprivate var threads: [Thread] = []
        fileprivate var arriving: InputEvent?

        mutating func disableLatestTap() {
            if !taps.isEmpty { taps[taps.count - 1].isEnabled = false }
        }
    }

    fileprivate struct Receiver: @unchecked Sendable {
        // Called only on the thread of `runLoop`.
        let receive: (CGEventType, CGEvent) -> EventTap.Verdict
        let runLoop: CFRunLoop
    }

    // Every access to `state` holds `condition`.
    private let condition = NSCondition()
    private var state = State()

    var system: EventTapHost.System {
        EventTapHost.System(
            parse: { [self] _, _ in read(\.arriving) },
            isKeyDown: { [self] keyCode in read { $0.keyboard.isDown(keyCode) } },
            isTrusted: { [self] in read(\.isTrusted) },
            canListen: { [self] in read(\.canListen) },
            now: { [self] in read(\.time) },
            makeTap: { [self] in makeTap(options: $0, mask: $1, receive: $2) }
        )
    }

    var record: @Sendable ([ShortcutMatcher.Event]) -> Void {
        { [self] events in update { $0.events += events } }
    }

    func read<Value>(_ value: (State) -> Value) -> Value {
        condition.withLock { value(state) }
    }

    @discardableResult
    func update<Value>(_ change: (inout State) -> Value) -> Value {
        condition.withLock {
            defer { condition.broadcast() }
            return change(&state)
        }
    }

    func wait(seconds: TimeInterval, until isTrue: (State) -> Bool) -> Bool {
        let deadline = Date(timeIntervalSinceNow: seconds)
        return condition.withLock {
            while !isTrue(state) {
                if !condition.wait(until: deadline) { return isTrue(state) }
            }
            return true
        }
    }

    /// Delivers on the tap's thread, inside its run loop, as the system does. Returns what the host answered.
    @discardableResult
    func deliver(
        _ type: CGEventType = .null,
        sourceLocation: SourceLocation = #_sourceLocation,
        _ input: ((inout ShortcutKeyboard, TimeInterval) -> InputEvent)? = nil
    ) -> EventTap.Verdict? {
        let receiver = update { state -> Receiver? in
            state.arriving = input?(&state.keyboard, state.time)
            return state.taps.last?.isRemoved == false ? state.receivers.last : nil
        }
        guard let receiver else {
            Issue.record("there is no tap that could receive the event", sourceLocation: sourceLocation)
            return nil
        }
        let done = DispatchSemaphore(value: 0)
        let answer = Answer()
        CFRunLoopPerformBlock(receiver.runLoop, CFRunLoopMode.defaultMode.rawValue) {
            answer.value = receiver.receive(type, CGEvent(source: nil)!)
            let afterDelivery = self.update { state in
                if state.disablesTapAfterDelivery { state.disableLatestTap() }
                state.disablesTapAfterDelivery = false
                defer { state.afterDelivery = nil }
                return state.afterDelivery
            }
            afterDelivery?()
            done.signal()
        }
        CFRunLoopWakeUp(receiver.runLoop)
        guard done.wait(timeout: .now() + 5) == .success else {
            Issue.record("the tap's thread did not take the event", sourceLocation: sourceLocation)
            return nil
        }
        return answer.value
    }

    private func makeTap(
        options: CGEventTapOptions,
        mask: CGEventMask,
        receive: @escaping (CGEventType, CGEvent) -> EventTap.Verdict
    ) -> EventTap? {
        let runLoop = CFRunLoopGetCurrent()!
        // A run loop with no source returns at once. The port of a real tap is the source that keeps the host's thread waiting.
        var context = CFRunLoopSourceContext()
        let port = CFRunLoopSourceCreate(nil, 0, &context)!
        return update { state -> EventTap? in
            guard state.makesTaps else { return nil }
            let index = state.taps.count
            state.taps.append(Tap(options: options, mask: mask, threadName: Thread.current.name))
            state.receivers.append(Receiver(receive: receive, runLoop: runLoop))
            state.threads.append(Thread.current)
            CFRunLoopAddSource(runLoop, port, .defaultMode)
            return EventTap(
                enable: { [self] in update { $0.taps[index].isEnabled = true } },
                isEnabled: { [self] in
                    update { state in
                        state.enabledReads += 1
                        return state.taps[index].isEnabled
                    }
                },
                remove: { [self] in
                    CFRunLoopRemoveSource(runLoop, port, .defaultMode)
                    update { $0.taps[index].isRemoved = true }
                }
            )
        }
    }

    private final class Answer: @unchecked Sendable {
        // Written on the tap's thread before `done` is signalled, and read after it.
        var value: EventTap.Verdict?
    }
}

private func key(_ code: Int) -> KeyCode {
    KeyCode(rawValue: UInt16(code))!
}
