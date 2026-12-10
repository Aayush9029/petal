import ApplicationServices
import CoreGraphics
import Foundation
import Shared
import Synchronization

final class EventTapHost: Sendable {
    struct System: Sendable {
        var parse: @Sendable (CGEventType, CGEvent) -> InputEvent?
        var isKeyDown: @Sendable (CGKeyCode) -> Bool
        var isTrusted: @Sendable () -> Bool
        var canListen: @Sendable () -> Bool
        var now: @Sendable () -> TimeInterval
        var makeTap: @Sendable (CGEventTapOptions, CGEventMask, _ receive: @escaping (CGEventType, CGEvent) -> EventTap.Verdict) -> EventTap?

        static let live = System(
            parse: { InputEvent(type: $0, event: $1) },
            // The session's state lacks a key whose event a session tap dropped, and the hardware's state lacks a key that an app posted.
            isKeyDown: { CGEventSource.keyState(.hidSystemState, key: $0) || CGEventSource.keyState(.combinedSessionState, key: $0) },
            isTrusted: { AXIsProcessTrusted() },
            canListen: { CGPreflightListenEventAccess() },
            now: { InputEvent.now },
            makeTap: EventTap.live
        )
    }

    private struct Mailbox {
        var isRunning = false
        var runLoop: CFRunLoop?
        var work: [@Sendable (TapSession) -> Void] = []

        mutating func post(_ work: @escaping @Sendable (TapSession) -> Void) {
            self.work.append(work)
            guard let runLoop else { return }
            // The block stays queued if the thread is between two runs of its loop, so the wake-up is never lost.
            CFRunLoopPerformBlock(runLoop, CFRunLoopMode.defaultMode.rawValue) { convergeNow() }
            CFRunLoopWakeUp(runLoop)
        }
    }

    static let threadName = "Petal shortcut event tap"

    private let system: System
    private let matcher: ShortcutMatcher
    private let emit: @Sendable ([ShortcutMatcher.Event]) -> Void
    private let mailbox = Mutex(Mailbox())
    private let disables = DisableLimit()

    init(
        system: System = .live,
        matcher: ShortcutMatcher = ShortcutMatcher(),
        emit: @escaping @Sendable ([ShortcutMatcher.Event]) -> Void
    ) {
        self.system = system
        self.matcher = matcher
        self.emit = emit
    }

    func serve(_ triggers: [ShortcutAction: ShortcutTrigger], accessibilityGranted: Bool) {
        guard accessibilityGranted || system.canListen() else {
            performIfThreadRuns { $0.stopServing() }
            return
        }
        let serve: @Sendable (TapSession) -> Void = { $0.serve(triggers, maySwallow: accessibilityGranted) }
        if triggers.isEmpty {
            performIfThreadRuns(serve)
        } else {
            performStartingThread(serve)
        }
    }

    func performIfThreadRuns(_ work: @escaping @Sendable (TapSession) -> Void) {
        mailbox.withLock { mailbox in
            if mailbox.isRunning { mailbox.post(work) }
        }
    }

    func performStartingThread(_ work: @escaping @Sendable (TapSession) -> Void) {
        let wasRunning = mailbox.withLock { mailbox in
            defer { mailbox.isRunning = true }
            mailbox.post(work)
            return mailbox.isRunning
        }
        guard !wasRunning else { return }
        let thread = Thread { [self] in run() }
        thread.name = Self.threadName
        // An active tap holds every key event of the session until its callback returns.
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    private func run() {
        let session = TapSession(system: system, matcher: matcher, emit: emit, disables: disables)
        mailbox.withLock { $0.runLoop = CFRunLoopGetCurrent() }
        while true {
            let work = mailbox.withLock { mailbox in
                defer { mailbox.work = [] }
                return mailbox.work
            }
            for work in work { work(session) }
            session.converge()
            if session.hasTap {
                CFRunLoopRun()
                continue
            }
            let isFinished = mailbox.withLock { mailbox in
                guard mailbox.work.isEmpty else { return false }
                mailbox = Mailbox()
                return true
            }
            if isFinished { return }
        }
    }
}

final class TapSession {
    private struct Shape: Equatable {
        var swallows: Bool
        var seesMouseDown: Bool

        var mask: CGEventMask {
            let keys: [CGEventType] = [.keyDown, .keyUp, .flagsChanged, .systemDefined]
            let clicks: [CGEventType] = seesMouseDown ? [.leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel] : []
            return (keys + clicks).reduce(0) { $0 | 1 << CGEventMask($1.rawValue) }
        }
    }

    private struct Tap {
        let handle: EventTap
        let shape: Shape
    }

    private let system: EventTapHost.System
    private let emit: @Sendable ([ShortcutMatcher.Event]) -> Void
    private let restingMatcher: ShortcutMatcher
    private var matcher: ShortcutMatcher
    private var isServing = false
    private var maySwallow = false
    private var tap: Tap?
    private var timer: CFRunLoopTimer?
    private var timerDeadline: TimeInterval?
    private let disables: DisableLimit

    fileprivate init(
        system: EventTapHost.System,
        matcher: ShortcutMatcher,
        emit: @escaping @Sendable ([ShortcutMatcher.Event]) -> Void,
        disables: DisableLimit
    ) {
        self.system = system
        self.emit = emit
        self.disables = disables
        restingMatcher = matcher
        self.matcher = matcher
    }

    fileprivate var hasTap: Bool { tap != nil }

    fileprivate func serve(_ triggers: [ShortcutAction: ShortcutTrigger], maySwallow: Bool) {
        isServing = !triggers.isEmpty
        self.maySwallow = maySwallow
        report(matcher.setTriggers(triggers))
    }

    fileprivate func converge() {
        if !disables.allowsTap(at: system.now()) { removeTap() }
        // During Secure Input the tap sees no key-up, so a serve of the same triggers checks that a held trigger is still down.
        if matcher.isEngaged { resync() }
        let staysForSwallowedKey = tap?.shape.swallows == true && !matcher.canSwallow
        guard staysForSwallowedKey || tap?.shape != wantedShape else { return }
        resync()
        let shape = wantedShape
        guard tap?.shape != shape else { return }
        removeTap()
        guard let shape else { return }
        if disables.allowsTap(at: system.now()), install(shape) {
            resync()
        } else {
            stopServing()
        }
    }

    func tapWasDisabled() {
        guard let tap else { return }
        maySwallow = maySwallow && system.isTrusted()
        if maySwallow || system.canListen(), disables.allowsDisable(at: system.now()) {
            tap.handle.enable()
            resync()
        } else {
            stopServing()
        }
        convergeIfShapeChanged()
    }

    private var wantedShape: Shape? {
        let holdsSwallowedKey = tap?.shape.swallows == true && matcher.holdsSwallowedKey
        let swallows = maySwallow && (matcher.canSwallow || holdsSwallowedKey)
        guard isServing || swallows else { return nil }
        return Shape(swallows: swallows, seesMouseDown: matcher.wantsMouseDown)
    }

    private func receive(_ type: CGEventType, _ event: CGEvent) -> EventTap.Verdict {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            tapWasDisabled()
            return .pass
        }
        guard let input = system.parse(type, event) else { return .pass }
        let output = matcher.handle(input)
        let drops = output.swallow && tap?.shape.swallows == true
        if output.swallow, !drops, case let .keyDown(key, _) = input.kind { matcher.keyPassedThrough(key) }
        report(output.events)
        convergeIfShapeChanged()
        return drops ? .drop : .pass
    }

    private func convergeIfShapeChanged() {
        if tap?.shape != wantedShape { convergeNow() }
    }

    private func install(_ shape: Shape) -> Bool {
        let options: CGEventTapOptions = shape.swallows ? .defaultTap : .listenOnly
        guard let handle = system.makeTap(options, shape.mask, { [unowned self] in receive($0, $1) }) else { return false }
        tap = Tap(handle: handle, shape: shape)
        return true
    }

    private func removeTap() {
        tap?.handle.remove()
        tap = nil
    }

    fileprivate func stopServing() {
        isServing = false
        let events = matcher.setTriggers([:])
        matcher = restingMatcher
        report(events)
    }

    private func resync() {
        let modifiersDown = ModifierKey.allCases.filter { system.isKeyDown($0.keyCode) }
        let held = HeldModifiers(modifierKeysDown: Set(modifiersDown))
        report(matcher.resync(held: held, isKeyDown: { system.isKeyDown($0.rawValue) }, at: system.now()))
    }

    private func report(_ events: [ShortcutMatcher.Event]) {
        if !events.isEmpty { emit(events) }
        armTimer()
    }

    private func armTimer() {
        let deadline = matcher.nextDeadline
        guard deadline != timerDeadline else { return }
        if let timer { CFRunLoopTimerInvalidate(timer) }
        timerDeadline = deadline
        timer = deadline.flatMap { deadline in
            let fireDate = CFAbsoluteTimeGetCurrent() + deadline - system.now()
            return CFRunLoopTimerCreateWithHandler(nil, fireDate, 0, 0, 0) { [weak self] _ in self?.settle(at: deadline) }
        }
        if let timer { CFRunLoopAddTimer(CFRunLoopGetCurrent(), timer, .defaultMode) }
    }

    private func settle(at deadline: TimeInterval) {
        timer = nil
        timerDeadline = nil
        // The system tells a tap that it was disabled only with a later event, and enabling the tap before that has no effect.
        if let tap, !tap.handle.isEnabled() {
            resync()
            convergeIfShapeChanged()
            return
        }
        // The timer runs on the wall clock, so it can fire a moment before the deadline on the event clock.
        report(matcher.advance(to: max(deadline, system.now())))
    }
}

private func convergeNow() {
    CFRunLoopStop(CFRunLoopGetCurrent())
}

struct EventTap {
    enum Verdict {
        case pass
        case drop
    }

    var enable: () -> Void
    var isEnabled: () -> Bool
    var remove: () -> Void
}

extension EventTap {
    static func live(options: CGEventTapOptions, mask: CGEventMask, receive: @escaping (CGEventType, CGEvent) -> Verdict) -> EventTap? {
        let receiver = Unmanaged.passRetained(Receiver(receive))
        guard let port = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: options,
            eventsOfInterest: mask,
            callback: { _, type, event, receiver in
                guard let receiver else { return Unmanaged.passUnretained(event) }
                let receive = Unmanaged<Receiver>.fromOpaque(receiver).takeUnretainedValue().receive
                switch autoreleasepool(invoking: { receive(type, event) }) {
                case .pass: return Unmanaged.passUnretained(event)
                case .drop: return nil
                }
            },
            userInfo: receiver.toOpaque()
        ), let source = CFMachPortCreateRunLoopSource(nil, port, 0) else {
            receiver.release()
            return nil
        }
        CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .defaultMode)
        CGEvent.tapEnable(tap: port, enable: true)
        return EventTap(
            enable: { CGEvent.tapEnable(tap: port, enable: true) },
            isEnabled: { CGEvent.tapIsEnabled(tap: port) },
            remove: {
                CGEvent.tapEnable(tap: port, enable: false)
                CFRunLoopRemoveSource(CFRunLoopGetCurrent(), source, .defaultMode)
                CFMachPortInvalidate(port)
                receiver.release()
            }
        )
    }

    private final class Receiver {
        let receive: (CGEventType, CGEvent) -> Verdict

        init(_ receive: @escaping (CGEventType, CGEvent) -> Verdict) {
            self.receive = receive
        }
    }
}

final class DisableLimit: Sendable {
    static let disablesAllowed = 3
    static let window: TimeInterval = 10
    static let backOff: TimeInterval = 60

    private struct State {
        var recent: [TimeInterval] = []
        var backOffEnd: TimeInterval?
    }

    private let state = Mutex(State())

    func allowsDisable(at time: TimeInterval) -> Bool {
        state.withLock { state in
            state.recent = state.recent.filter { time - $0 < Self.window } + [time]
            guard state.recent.count > Self.disablesAllowed else { return true }
            state.backOffEnd = time + Self.backOff
            return false
        }
    }

    func allowsTap(at time: TimeInterval) -> Bool {
        state.withLock { state in state.backOffEnd.map { time >= $0 } ?? true }
    }
}

private extension ModifierKey {
    var keyCode: CGKeyCode { Self.keyCodes[self]! }

    private static let keyCodes = Dictionary(
        uniqueKeysWithValues: (CGKeyCode.min...0x7F).compactMap { code in ModifierKey(keyCode: code).map { ($0, code) } }
    )
}
