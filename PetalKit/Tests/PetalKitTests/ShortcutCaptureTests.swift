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
    func `a chord is stored at its key press, and the pause lasts until that key comes up`() {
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
        #expect(stored.triggers == [optionSpace])
    }

    @Test
    func `a lone Fn is stored when the wait for a second press ends, and the pause ends with it`() {
        var keyboard = EventKeyboard()
        begin()

        _ = capture.handle(keyboard.press(.function, at: start))
        _ = capture.handle(keyboard.release(.function, at: start + 0.1))
        #expect(stored.triggers == [])
        #expect(pauses.active == 1)

        capture.advance(to: start + 0.6)

        #expect(stored.triggers == [fnAlone])
        #expect(capture.phase == .confirmed)
        #expect(pauses.active == 0)
    }

    @Test
    func `the capture's own timer ends the wait for a second press`() async {
        var keyboard = EventKeyboard()
        begin()
        let now = ProcessInfo.processInfo.systemUptime

        _ = capture.handle(keyboard.press(.function, at: now))
        _ = capture.handle(keyboard.release(.function, at: now))
        await clock.advance(by: .milliseconds(200))
        #expect(stored.triggers == [])

        await clock.advance(by: .milliseconds(200))
        await settle { !stored.triggers.isEmpty }
        #expect(stored.triggers == [fnAlone])
    }

    @Test
    func `a double-tap of Fn is stored at the second press`() {
        var keyboard = EventKeyboard()
        begin()

        _ = capture.handle(keyboard.press(.function, at: start))
        _ = capture.handle(keyboard.release(.function, at: start + 0.1))
        _ = capture.handle(keyboard.press(.function, at: start + 0.3))

        #expect(stored.triggers == [.doubleTap(.function)])
        #expect(pauses.active == 0)
    }

    @Test
    func `a lone letter stores nothing and leaves the capture open, and Escape then cancels it`() {
        let keyboard = EventKeyboard()
        begin()

        _ = capture.handle(keyboard.keyDown(kVK_ANSI_A, at: start))
        _ = capture.handle(keyboard.keyUp(kVK_ANSI_A, at: start + 0.1))
        capture.advance(to: start + 0.6)

        #expect(listeningStatus == .hint)
        #expect(pauses.active == 1)

        #expect(capture.handle(keyboard.keyDown(kVK_Escape, at: start + 1)) == nil)
        #expect(capture.phase == .idle)
        #expect(capture.handle(keyboard.keyDown(kVK_Escape, isRepeat: true, at: start + 1.5)) == nil)
        #expect(capture.handle(keyboard.keyUp(kVK_Escape, at: start + 1.6)) == nil)

        #expect(stored.triggers == [])
        #expect(pauses.active == 0)
    }

    @Test
    func `a lone Tab ends the capture and goes on to move focus, and so do the events after it`() {
        var keyboard = EventKeyboard()
        begin()
        _ = capture.handle(keyboard.press(.leftShift, at: start))

        let tab = keyboard.keyDown(kVK_Tab, at: start + 0.1)
        #expect(capture.handle(tab) === tab)
        #expect(capture.phase == .idle)
        #expect(pauses.active == 0)
        #expect(capture.handle(keyboard.keyUp(kVK_Tab, at: start + 0.2)) != nil)
        #expect(capture.handle(keyboard.keyDown(kVK_Tab, at: start + 0.3)) != nil)
        #expect(stored.triggers == [])
    }

    @Test
    func `Petal's own paste passes on while the recorder listens and is not recorded`() {
        var keyboard = EventKeyboard()
        begin()
        let command = keyboard.press(.leftCommand, at: start)
        let v = keyboard.keyDown(kVK_ANSI_V, at: start + 0.01)
        let vUp = keyboard.keyUp(kVK_ANSI_V, at: start + 0.02)
        let commandUp = keyboard.release(.leftCommand, at: start + 0.03)

        for event in [command, v, vUp, commandUp].map(EventKeyboard.postedByThisProcess) {
            #expect(capture.handle(event) === event)
        }
        #expect(listeningStatus == .waiting)

        _ = capture.handle(keyboard.press(.function, at: start + 0.1))
        _ = capture.handle(keyboard.release(.function, at: start + 0.2))
        capture.advance(to: start + 0.7)
        #expect(stored.triggers == [fnAlone])
    }

    @Test
    func `an event that the recorder cannot read passes on while it listens`() {
        let keyboard = EventKeyboard()
        begin()
        let capsLock = keyboard.capsLock(at: start)

        #expect(capture.handle(capsLock) === capsLock)
        #expect(listeningStatus == .waiting)
    }

    @Test
    func `cancelling ends the pause and passes later events on`() {
        var keyboard = EventKeyboard()
        begin()
        _ = capture.handle(keyboard.press(.leftOption, at: start))

        capture.cancel()

        #expect(capture.phase == .idle)
        #expect(pauses.active == 0)
        #expect(capture.handle(keyboard.keyDown(kVK_Space, at: start + 0.1)) != nil)
        #expect(stored.triggers == [])
    }

    @Test
    func `a capture that is released in the middle of a recording ends its pause`() {
        var keyboard = EventKeyboard()
        var capture: ShortcutCapture? = withDependencies { $0.continuousClock = clock } operation: { ShortcutCapture() }
        capture?.begin(for: .dictate, suspend: pauses.begin, store: stored.append)
        _ = capture?.handle(keyboard.press(.leftOption, at: start))
        #expect(pauses.active == 1)

        capture = nil

        #expect(pauses.active == 0)
    }

    @Test
    func `a click on the recorder while it listens does not start again`() {
        begin()
        begin()

        #expect(pauses.begun == 1)
        #expect(pauses.active == 1)
    }

    @Test
    func `a new recording can begin while the key of the last one is still down`() {
        var keyboard = EventKeyboard()
        begin()
        _ = capture.handle(keyboard.press(.leftOption, at: start))
        _ = capture.handle(keyboard.keyDown(kVK_Space, at: start + 0.1))

        begin()

        #expect(capture.isListening)
        #expect(pauses.begun == 2)
        #expect(pauses.active == 1)
    }

    @Test
    func `the confirmation ends by itself`() async {
        var keyboard = EventKeyboard()
        begin()
        _ = capture.handle(keyboard.press(.function, at: start))
        _ = capture.handle(keyboard.release(.function, at: start + 0.1))
        _ = capture.handle(keyboard.press(.function, at: start + 0.2))
        #expect(capture.phase == .confirmed)

        await clock.advance(by: .milliseconds(1400))
        #expect(capture.phase == .confirmed)
        await clock.advance(by: .milliseconds(100))
        await settle { capture.phase != .confirmed }

        #expect(capture.phase == .idle)
    }

    @Test
    func `a click on the checkmark right after a recording keeps the shortcut`() {
        var keyboard = EventKeyboard()
        let setting = SettingStore(.off)
        capture.begin(for: .dictate, suspend: pauses.begin) { setting.binding.wrappedValue = .on($0) }
        _ = capture.handle(keyboard.press(.function, at: start))
        _ = capture.handle(keyboard.release(.function, at: start + 0.1))
        capture.advance(to: start + 0.6)

        let checkmark = face(showing: setting.value).trailing
        #expect(checkmark == .confirmed)
        checkmark?.click(capture: capture, setting: setting.binding)

        #expect(setting.value == .on(fnAlone))
        #expect(setting.writes == 1)
    }

    @Test
    func `a click on the cross while recording cancels and keeps the shortcut`() {
        let setting = SettingStore(.on(fnAlone))
        begin()

        let cross = face(showing: setting.value).trailing
        #expect(cross == .cancel)
        cross?.click(capture: capture, setting: setting.binding)

        #expect(capture.phase == .idle)
        #expect(pauses.active == 0)
        #expect(setting.value == .on(fnAlone))
        #expect(setting.writes == 0)
    }

    @Test
    func `a click on the cross beside a stored shortcut clears it`() {
        let setting = SettingStore(.on(fnAlone))

        let cross = face(showing: setting.value).trailing
        #expect(cross == .clear)
        cross?.click(capture: capture, setting: setting.binding)

        #expect(setting.value == .off)
    }

    private func face(showing setting: ShortcutSetting) -> RecorderFace {
        RecorderFace(trigger: ShortcutAction.dictate.acceptedTrigger(in: setting), phase: capture.phase) { _ in [] }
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
    func `a key held since before the capture began is no taken key, and Fn alone is stored`() {
        var keyboard = EventKeyboard()
        keyboardState.press(kVK_ANSI_A)
        begin()

        _ = capture.handle(keyboard.press(.function, at: start))
        _ = capture.handle(keyboard.release(.function, at: start + 0.1))
        capture.advance(to: start + 0.6)

        #expect(stored.triggers == [fnAlone])
    }

    @Test
    func `Control and Option with a key that another app takes are refused when the first of them comes up`() {
        var keyboard = EventKeyboard()
        begin()
        _ = capture.handle(keyboard.press(.leftControl, at: start))
        _ = capture.handle(keyboard.press(.leftOption, at: start + 0.1))
        keyboardState.press(kVK_Space)

        _ = capture.handle(keyboard.release(.leftOption, at: start + 0.3))

        #expect(listeningStatus == .refused(.keyTaken))
        _ = capture.handle(keyboard.release(.leftControl, at: start + 0.4))
        keyboardState.release(kVK_Space)
        capture.advance(to: start + 1)
        #expect(stored.triggers == [])
    }

    @Test
    func `a key that macOS takes while Fn waits for its second press is caught when the wait ends`() {
        var keyboard = EventKeyboard()
        begin()
        _ = capture.handle(keyboard.press(.function, at: start))
        _ = capture.handle(keyboard.release(.function, at: start + 0.1))
        keyboardState.press(kVK_F5)

        capture.advance(to: start + 0.5)

        #expect(listeningStatus == .refused(.keyTaken))
        #expect(stored.triggers == [])
    }

    @Test
    func `one poll step sees a taken key come up, and the refusal lasts until Option is up`() {
        var keyboard = EventKeyboard()
        begin()
        _ = capture.handle(keyboard.press(.leftOption, at: start))
        keyboardState.press(kVK_Space)
        capture.pollKeyboard()
        #expect(listeningStatus == .showing(ModifierSet(option: .either)))
        keyboardState.release(kVK_Space)
        capture.pollKeyboard()
        #expect(listeningStatus == .refused(.keyTaken))

        _ = capture.handle(keyboard.press(.leftShift, at: start + 0.3))
        _ = capture.handle(keyboard.release(.leftShift, at: start + 0.4))
        _ = capture.handle(keyboard.release(.leftOption, at: start + 0.5))
        capture.advance(to: start + 1)

        #expect(listeningStatus == .refused(.keyTaken))
        #expect(stored.triggers == [])
    }

    @Test
    func `the capture polls the keyboard by itself, often enough to see a key taken for 30 ms between two events`() async {
        var keyboard = EventKeyboard()
        begin()
        await untilAsleep(clock)
        _ = capture.handle(keyboard.press(.leftOption, at: start))
        keyboardState.press(kVK_Space)
        await clock.advance(by: .milliseconds(30))
        keyboardState.release(kVK_Space)
        await clock.advance(by: .milliseconds(30))
        await settle { listeningStatus == .refused(.keyTaken) }

        #expect(listeningStatus == .refused(.keyTaken))
        _ = capture.handle(keyboard.release(.leftOption, at: start + 0.5))
        capture.advance(to: start + 1)
        #expect(stored.triggers == [])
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

    @Test
    func `F13 alone and F13 twice are stored while their key state leads their events`() {
        let keyboard = EventKeyboard()
        let f13 = KeyCode(rawValue: UInt16(kVK_F13))!
        begin()
        keyboardState.press(kVK_F13)
        capture.pollKeyboard()
        _ = capture.handle(keyboard.keyDown(kVK_F13, at: start))
        _ = capture.handle(keyboard.keyDown(kVK_F13, isRepeat: true, at: start + 0.5))
        keyboardState.release(kVK_F13)
        capture.pollKeyboard()
        _ = capture.handle(keyboard.keyUp(kVK_F13, at: start + 0.6))
        capture.advance(to: start + 1)
        #expect(stored.triggers == [.chord(KeyChord(modifiers: ModifierSet(), key: f13))])

        begin()
        for offset in [2.0, 2.2] {
            keyboardState.press(kVK_F13)
            capture.pollKeyboard()
            _ = capture.handle(keyboard.keyDown(kVK_F13, at: start + offset))
            keyboardState.release(kVK_F13)
            capture.pollKeyboard()
            _ = capture.handle(keyboard.keyUp(kVK_F13, at: start + offset + 0.1))
        }
        #expect(stored.triggers.last == .doubleTap(.key(f13)))
    }

    @Test
    func `a media key that AppKit delivers stores nothing and shows the hint`() {
        var keyboard = EventKeyboard()
        begin()
        _ = capture.handle(keyboard.press(.leftOption, at: start))

        #expect(capture.handle(keyboard.mediaKey(at: start + 0.1)) == nil)
        _ = capture.handle(keyboard.release(.leftOption, at: start + 0.2))
        capture.advance(to: start + 1)

        #expect(listeningStatus == .refused(.keyTaken))
        #expect(stored.triggers == [])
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

    @Test
    func `closing the window in the middle of a recording ends the capture and the pause`() {
        window.close()

        expectEnded()
    }

    @Test
    func `removing the recorder from its window ends the capture and the pause`() {
        responder.removeFromSuperview()

        expectEnded()
    }

    @Test
    func `a window that stops being the key window ends the capture and the pause`() {
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)

        expectEnded()
    }

    @Test
    func `another view that takes the keyboard ends the capture and the pause`() {
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 100, height: 22))
        window.contentView?.addSubview(field)

        window.makeFirstResponder(field)

        expectEnded()
    }

    @Test
    func `a recorder takes the keyboard only while it listens`() {
        #expect(responder.acceptsFirstResponder)

        capture.cancel()
        #expect(!responder.acceptsFirstResponder)

        capture.begin(for: .dictate, suspend: pauses.begin, store: stored.append)
        #expect(responder.acceptsFirstResponder)
    }

    private func expectEnded(sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(capture.phase == .idle, sourceLocation: sourceLocation)
        #expect(pauses.active == 0, sourceLocation: sourceLocation)
        #expect(stored.triggers == [], sourceLocation: sourceLocation)
    }
}

@MainActor
struct InputEventFromNSEventTests {
    @Test
    func `key events from AppKit read the same as the events of the matcher's keyboard`() {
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
    }

    @Test
    func `Caps Lock and events that are not from the keyboard are not input`() {
        let capsLock = EventKeyboard().capsLock(at: 0)
        let click = EventKeyboard.fromHardware(NSEvent.mouseEvent(
            with: .leftMouseDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
            eventNumber: 0, clickCount: 1, pressure: 1
        )!)

        #expect(InputEvent(capsLock) == nil)
        #expect(InputEvent(click) == nil)
    }

    @Test
    func `key events that this process posted are not input`() {
        var keyboard = EventKeyboard()
        let events = [keyboard.press(.leftCommand, at: 1), keyboard.keyDown(kVK_ANSI_V, at: 2), keyboard.keyUp(kVK_ANSI_V, at: 3), keyboard.mediaKey(at: 4)]

        for event in events {
            #expect(InputEvent(event) != nil)
            #expect(InputEvent(EventKeyboard.postedByThisProcess(event)) == nil)
        }
    }
}

@MainActor
private final class SettingStore {
    private(set) var value: ShortcutSetting
    private(set) var writes = 0

    init(_ value: ShortcutSetting) {
        self.value = value
    }

    var binding: Binding<ShortcutSetting> {
        Binding {
            self.value
        } set: {
            self.writes += 1
            self.value = $0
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
