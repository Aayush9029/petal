import AppKit
import Carbon.HIToolbox
import Dependencies
import Shared
@testable import ShortcutClient
import SwiftUI
import Synchronization
import Testing

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct ShortcutCaptureTests {
    private let clock = TestClock()
    private let capture: ShortcutCapture
    private let pauses = Pauses()
    private let stored = Stored()
    private let start = ProcessInfo.processInfo.systemUptime

    init() {
        let clock = clock
        capture = withDependencies { $0.continuousClock = clock } operation: { ShortcutCapture() }
    }

    @Test
    func `recording a chord holds the pause until its key comes up, and a new recording can begin before that`() {
        var keyboard = EventKeyboard()
        begin()
        #expect(pauses.active == 1)

        #expect(capture.handle(keyboard.press(.leftOption, at: start)) == nil)
        #expect(capture.handle(keyboard.keyDown(kVK_Space, at: start + 0.1)) == nil)

        #expect(stored.triggers == [optionSpace])
        #expect(capture.phase == .confirmed)
        #expect(pauses.active == 1)

        #expect(capture.handle(keyboard.keyDown(kVK_Space, isRepeat: true, at: start + 0.6)) == nil)
        #expect(capture.handle(keyboard.release(.leftOption, at: start + 0.7)) != nil)
        #expect(pauses.active == 1)
        #expect(capture.handle(keyboard.keyUp(kVK_Space, at: start + 0.8)) == nil)
        #expect(pauses.active == 0)

        #expect(capture.handle(keyboard.keyDown(kVK_Space, at: start + 1)) != nil)

        begin()
        _ = capture.handle(keyboard.press(.leftOption, at: start + 1.1))
        _ = capture.handle(keyboard.keyDown(kVK_Space, at: start + 1.2))
        begin()
        #expect(capture.isListening)
        #expect(pauses.begun == 3)
        #expect(pauses.active == 1)
    }

    @Test
    func `the capture timer settles a single press and later clears confirmation`() async {
        var keyboard = EventKeyboard()
        begin()
        let now = ProcessInfo.processInfo.systemUptime

        _ = capture.handle(keyboard.press(.function, at: now))
        _ = capture.handle(keyboard.release(.function, at: now))
        await clock.advance(by: .milliseconds(200))
        #expect(stored.triggers == [])
        #expect(pauses.active == 1)

        await clock.advance(by: .milliseconds(200))
        await settle { !stored.triggers.isEmpty }
        #expect(stored.triggers == [fnAlone])
        #expect(capture.phase == .confirmed)
        #expect(pauses.active == 0)

        await clock.advance(by: .milliseconds(1400))
        #expect(capture.phase == .confirmed)
        await clock.advance(by: .milliseconds(100))
        await settle { capture.phase != .confirmed }
        #expect(capture.phase == .idle)
    }

    @Test
    func `Escape cancels and swallows its key-up, while Tab ends capture and passes through to move focus`() {
        var keyboard = EventKeyboard()
        begin()

        #expect(capture.handle(keyboard.keyDown(kVK_Escape, at: start)) == nil)
        #expect(capture.phase == .idle)
        #expect(capture.handle(keyboard.keyDown(kVK_Escape, isRepeat: true, at: start + 0.5)) == nil)
        #expect(capture.handle(keyboard.keyUp(kVK_Escape, at: start + 0.6)) == nil)
        #expect(pauses.active == 0)

        begin()
        _ = capture.handle(keyboard.press(.leftShift, at: start + 1))
        let tab = keyboard.keyDown(kVK_Tab, at: start + 1.1)
        #expect(capture.handle(tab) === tab)
        #expect(capture.phase == .idle)
        #expect(pauses.active == 0)
        #expect(capture.handle(keyboard.keyUp(kVK_Tab, at: start + 1.2)) != nil)
        #expect(stored.triggers == [])
    }

    @Test
    func `own-process paste and unreadable events pass through without affecting recording`() {
        var keyboard = EventKeyboard()
        begin()
        let paste = [
            keyboard.press(.leftCommand, at: start),
            keyboard.keyDown(kVK_ANSI_V, at: start + 0.01),
            keyboard.keyUp(kVK_ANSI_V, at: start + 0.02),
            keyboard.release(.leftCommand, at: start + 0.03),
        ].map(EventKeyboard.postedByThisProcess)

        for event in paste {
            #expect(capture.handle(event) === event)
        }
        let capsLock = keyboard.capsLock(at: start + 0.05)
        #expect(capture.handle(capsLock) === capsLock)
        #expect(listeningStatus == .waiting)

        _ = capture.handle(keyboard.press(.function, at: start + 0.1))
        _ = capture.handle(keyboard.release(.function, at: start + 0.2))
        capture.advance(to: start + 0.7)
        #expect(stored.triggers == [fnAlone])
    }

    @Test
    func `cancelling, releasing, or beginning twice keep the pause balanced`() {
        var keyboard = EventKeyboard()
        begin()
        begin()
        #expect(pauses.begun == 1)
        #expect(pauses.active == 1)

        _ = capture.handle(keyboard.press(.leftOption, at: start))
        capture.cancel()
        #expect(capture.phase == .idle)
        #expect(pauses.active == 0)
        #expect(capture.handle(keyboard.keyDown(kVK_Space, at: start + 0.1)) != nil)

        var temporary: ShortcutCapture? = withDependencies { $0.continuousClock = clock } operation: { ShortcutCapture() }
        temporary?.begin(for: .dictate, suspend: pauses.begin, store: stored.append)
        #expect(pauses.active == 1)
        temporary = nil
        #expect(pauses.active == 0)
        #expect(stored.triggers == [])
    }

    private var listeningStatus: ShortcutRecording.Status? {
        if case let .listening(recording) = capture.phase { recording.status } else { nil }
    }

    private func begin() {
        capture.begin(for: .dictate, suspend: pauses.begin, store: stored.append)
    }
}

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct ShortcutCaptureKeyStateTests {
    enum Ending: CaseIterable {
        case cancel, escape, tab, chord, singlePress
    }

    private let keyboardState = KeyboardState()
    private let clock = TestClock()
    private let capture: ShortcutCapture
    private let pauses = Pauses()
    private let stored = Stored()
    private let start = ProcessInfo.processInfo.systemUptime

    init() {
        capture = Self.makeCapture(keyboardState: keyboardState, clock: clock)
    }

    @Test
    func `polling catches a 30 ms taken key and AppKit media keys while pre-held keys do not refuse a shortcut`() async {
        var keyboard = EventKeyboard()
        keyboardState.press(kVK_ANSI_A)
        begin()
        _ = capture.handle(keyboard.press(.function, at: start))
        _ = capture.handle(keyboard.release(.function, at: start + 0.1))
        capture.advance(to: start + 0.6)
        #expect(stored.triggers == [fnAlone])

        begin()
        await untilAsleep(clock)
        _ = capture.handle(keyboard.press(.leftOption, at: start + 1))
        keyboardState.press(kVK_Space)
        await clock.advance(by: .milliseconds(30))
        keyboardState.release(kVK_Space)
        await clock.advance(by: .milliseconds(30))
        await settle { listeningStatus == .refused(.keyTaken) }
        #expect(listeningStatus == .refused(.keyTaken))
        _ = capture.handle(keyboard.release(.leftOption, at: start + 1.5))
        capture.advance(to: start + 2)

        _ = capture.handle(keyboard.press(.leftOption, at: start + 3))
        #expect(capture.handle(keyboard.mediaKey(at: start + 3.1)) == nil)
        _ = capture.handle(keyboard.release(.leftOption, at: start + 3.2))
        capture.advance(to: start + 4)
        #expect(listeningStatus == .refused(.keyTaken))
        #expect(stored.triggers == [fnAlone])
    }

    @Test(arguments: Ending.allCases)
    func `the poll stops when the capture ends`(ending: Ending) async {
        var keyboard = EventKeyboard()
        begin()
        await untilAsleep(clock)
        let readAtBegin = keyboardState.reads
        await clock.advance(by: .milliseconds(10))
        await settle { keyboardState.reads > readAtBegin }
        #expect(keyboardState.reads > readAtBegin)

        switch ending {
        case .cancel:
            capture.cancel()
        case .escape:
            _ = capture.handle(keyboard.keyDown(kVK_Escape, at: start))
        case .tab:
            _ = capture.handle(keyboard.keyDown(kVK_Tab, at: start))
        case .chord:
            _ = capture.handle(keyboard.press(.leftOption, at: start))
            _ = capture.handle(keyboard.keyDown(kVK_Space, at: start + 0.1))
        case .singlePress:
            _ = capture.handle(keyboard.press(.function, at: start))
            _ = capture.handle(keyboard.release(.function, at: start + 0.1))
            capture.advance(to: start + 0.6)
        }
        #expect(!capture.isListening)
        let reads = keyboardState.reads
        await clock.advance(by: .seconds(2))

        #expect(keyboardState.reads == reads)
        await #expect(throws: Never.self) { try await clock.checkSuspension() }
    }

    @Test
    func `the poll stops when the capture is released`() async {
        var capture: ShortcutCapture? = Self.makeCapture(keyboardState: keyboardState, clock: clock)
        capture?.begin(for: .dictate, suspend: pauses.begin, store: stored.append)
        await untilAsleep(clock)
        let readAtBegin = keyboardState.reads
        await clock.advance(by: .milliseconds(10))
        await settle { keyboardState.reads > readAtBegin }
        #expect(keyboardState.reads > readAtBegin)

        capture = nil
        let reads = keyboardState.reads
        await clock.advance(by: .seconds(1))

        #expect(keyboardState.reads == reads)
        await #expect(throws: Never.self) { try await clock.checkSuspension() }
    }

    private var listeningStatus: ShortcutRecording.Status? {
        if case let .listening(recording) = capture.phase { recording.status } else { nil }
    }

    private func begin() {
        capture.begin(for: .dictate, suspend: pauses.begin, store: stored.append)
    }

    private static func makeCapture(keyboardState: KeyboardState, clock: TestClock<Duration>) -> ShortcutCapture {
        withDependencies {
            $0.shortcutClient.keysDown = { keyboardState.read() }
            $0.continuousClock = clock
        } operation: {
            ShortcutCapture()
        }
    }
}

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct ShortcutCaptureLifetimeTests {
    enum Loss: CaseIterable {
        case closeWindow, removeFromSuperview, resignKey, anotherFirstResponder
    }

    private let capture = withDependencies { $0.continuousClock = TestClock() } operation: { ShortcutCapture() }
    private let pauses = Pauses()
    private let stored = Stored()
    private let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled], backing: .buffered, defer: true)
    private let responder: CaptureResponderView

    init() {
        window.isReleasedWhenClosed = false
        responder = CaptureResponderView(capture: capture)
        window.contentView?.addSubview(responder)
        capture.begin(for: .dictate, suspend: pauses.begin, store: stored.append)
        window.makeFirstResponder(responder)
    }

    @Test(arguments: Loss.allCases)
    func `losing the window, superview, key status, or first responder ends the capture and pause`(loss: Loss) {
        switch loss {
        case .closeWindow:
            window.close()
        case .removeFromSuperview:
            responder.removeFromSuperview()
        case .resignKey:
            NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
        case .anotherFirstResponder:
            let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 100, height: 22))
            window.contentView?.addSubview(field)
            window.makeFirstResponder(field)
        }

        #expect(capture.phase == .idle)
        #expect(pauses.active == 0)
        #expect(stored.triggers == [])
    }

    @Test
    func `a recorder accepts first responder only while it listens`() {
        #expect(responder.acceptsFirstResponder)
        capture.cancel()
        #expect(!responder.acceptsFirstResponder)
        capture.begin(for: .dictate, suspend: pauses.begin, store: stored.append)
        #expect(responder.acceptsFirstResponder)
    }
}

@MainActor
struct InputEventFromNSEventTests {
    @Test
    func `AppKit keyboard and media events map to InputEvent while Caps Lock, mouse, and own-process events are ignored`() {
        var events = EventKeyboard()
        var inputs = ShortcutKeyboard()
        let space = KeyCode(rawValue: UInt16(kVK_Space))!
        let f13 = KeyCode(rawValue: UInt16(kVK_F13))!

        #expect(InputEvent(events.press(.rightOption, at: 1)) == inputs.press(.rightOption, at: 1))
        #expect(InputEvent(events.press(.function, at: 2)) == inputs.press(.function, at: 2))
        #expect(InputEvent(events.keyDown(kVK_Space, at: 3)) == inputs.press(space, at: 3))
        #expect(InputEvent(events.keyDown(kVK_Space, isRepeat: true, at: 4)) == inputs.autoRepeat(space, at: 4))
        #expect(InputEvent(events.keyUp(kVK_Space, at: 5)) == inputs.release(space, at: 5))
        #expect(InputEvent(events.release(.rightOption, at: 6)) == inputs.release(.rightOption, at: 6))
        #expect(InputEvent(events.release(.function, at: 7)) == inputs.release(.function, at: 7))
        #expect(InputEvent(events.keyDown(kVK_F13, at: 8)) == inputs.press(f13, at: 8))
        #expect(InputEvent(events.mediaKey(at: 9)) == inputs.mediaKey(at: 9))
        #expect(InputEvent(events.mediaKey(isRepeat: true, at: 10)) == inputs.mediaKey(isRepeat: true, at: 10))

        let click = EventKeyboard.fromHardware(NSEvent.mouseEvent(
            with: .leftMouseDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
            eventNumber: 0, clickCount: 1, pressure: 1
        )!)
        #expect(InputEvent(events.capsLock(at: 0)) == nil)
        #expect(InputEvent(click) == nil)

        for event in [events.press(.leftCommand, at: 11), events.keyDown(kVK_ANSI_V, at: 12), events.mediaKey(at: 13)] {
            #expect(InputEvent(event) != nil)
            #expect(InputEvent(EventKeyboard.postedByThisProcess(event)) == nil)
        }
    }
}

/// Lets the tasks that a clock step released run. It gives up after 100 ms, less than the capture's timers, so a timer that
/// slept on real time instead of the test clock cannot pass.
@MainActor
private func settle(until condition: () -> Bool) async {
    let giveUp = ContinuousClock.now + .milliseconds(100)
    while !condition(), ContinuousClock.now < giveUp { await Task.megaYield() }
}

/// Waits until a task sleeps on the clock, so that a step of the clock wakes it. Only the suite's time limit ends the wait.
private func untilAsleep(_ clock: TestClock<Duration>, sourceLocation: SourceLocation = #_sourceLocation) async {
    while (try? await clock.checkSuspension()) != nil {
        if Task.isCancelled {
            Issue.record("nothing sleeps on the test clock", sourceLocation: sourceLocation)
            return
        }
    }
}

private final class KeyboardState: Sendable {
    private let state = Mutex<(down: Set<KeyCode>, reads: Int)>(([], 0))

    var reads: Int { state.withLock { $0.reads } }

    func read() -> Set<KeyCode> {
        state.withLock {
            $0.reads += 1
            return $0.down
        }
    }

    func press(_ code: Int) {
        state.withLock { _ = $0.down.insert(KeyCode(rawValue: UInt16(code))!) }
    }

    func release(_ code: Int) {
        state.withLock { _ = $0.down.remove(KeyCode(rawValue: UInt16(code))!) }
    }
}

@MainActor
private final class Pauses {
    private(set) var begun = 0
    private(set) var active = 0

    func begin() -> ShortcutSuspension? {
        begun += 1
        active += 1
        return ShortcutSuspension { [weak self] in self?.active -= 1 }
    }
}

@MainActor
private final class Stored {
    private(set) var triggers: [ShortcutTrigger] = []

    func append(_ trigger: ShortcutTrigger) {
        triggers.append(trigger)
    }
}

private let fnAlone = ShortcutTrigger.chord(SingleKey.function.chord)
private let optionSpace = ShortcutTrigger.chord(KeyChord(modifiers: ModifierSet(option: .either), key: KeyCode(rawValue: UInt16(kVK_Space))!))
