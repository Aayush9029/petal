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
        var now: @Sendable () -> TimeInterval
        var makeTap: @Sendable (CGEventTapOptions, CGEventMask, _ receive: @escaping (CGEventType, CGEvent) -> Bool) -> EventTap?

        static let live = System(
            parse: { InputEvent(type: $0, event: $1) },
            isKeyDown: { CGEventSource.keyState(.combinedSessionState, key: $0) },
            isTrusted: { AXIsProcessTrusted() },
            now: { InputEvent.now },
            makeTap: EventTap.live
        )
    }

    private struct Mailbox {
        var isRunning = false
        var runLoop: CFRunLoop?
        var work: [@Sendable (TapSession) -> Void] = []
    }

    static let threadName = "Petal shortcut event tap"

    private let system: System
    private let matcher: ShortcutMatcher
    private let emit: @Sendable ([ShortcutMatcher.Event]) -> Void
    private let mailbox = Mutex(Mailbox())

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
        if accessibilityGranted {
            perform(startingThread: !triggers.isEmpty) { $0.serve(triggers) }
        } else {
            perform(startingThread: false) { $0.stopServing() }
        }
    }

    func perform(startingThread: Bool = true, _ work: @escaping @Sendable (TapSession) -> Void) {
        let mustStart = mailbox.withLock { mailbox in
            guard mailbox.isRunning || startingThread else { return false }
            mailbox.work.append(work)
            if let runLoop = mailbox.runLoop {
                // The block stays queued if the thread is between two runs of its loop, so the wake-up is never lost.
                CFRunLoopPerformBlock(runLoop, CFRunLoopMode.defaultMode.rawValue) { CFRunLoopStop(CFRunLoopGetCurrent()) }
                CFRunLoopWakeUp(runLoop)
            }
            let mustStart = !mailbox.isRunning
            mailbox.isRunning = true
            return mustStart
        }
        guard mustStart else { return }
        let thread = Thread { [self] in run() }
        thread.name = Self.threadName
        // An active tap holds every key event of the session until its callback returns.
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    private func run() {
        let session = TapSession(system: system, matcher: matcher, emit: emit)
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
            let keys: [CGEventType] = [.keyDown, .keyUp, .flagsChanged]
            let clicks: [CGEventType] = seesMouseDown ? [.leftMouseDown, .rightMouseDown, .otherMouseDown] : []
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
    private var tap: Tap?
    private var timer: CFRunLoopTimer?
    private var timerDeadline: TimeInterval?
    private var disables = DisableLimit()

    fileprivate init(system: EventTapHost.System, matcher: ShortcutMatcher, emit: @escaping @Sendable ([ShortcutMatcher.Event]) -> Void) {
        self.system = system
        self.emit = emit
        restingMatcher = matcher
        self.matcher = matcher
    }

    fileprivate var hasTap: Bool { tap != nil }

    fileprivate func serve(_ triggers: [ShortcutAction: ShortcutTrigger]) {
        isServing = !triggers.isEmpty
        report(matcher.setTriggers(triggers))
    }

    fileprivate func converge() {
        guard tap?.shape != wantedShape else { return }
        resync()
        let shape = wantedShape
        guard tap?.shape != shape else { return }
        removeTap()
        guard let shape else { return }
        if install(shape) {
            resync()
        } else {
            stopServing()
        }
    }

    func tapWasDisabled() {
        guard let tap else { return }
        guard system.isTrusted(), disables.allowsDisable(at: system.now()) else {
            stopServing()
            CFRunLoopStop(CFRunLoopGetCurrent())
            return
        }
        tap.handle.enable()
        resync()
    }

    private var wantedShape: Shape? {
        let holdsSwallowedKey = tap?.shape.swallows == true && !matcher.keysOfInterest.isEmpty
        guard isServing || holdsSwallowedKey else { return nil }
        return Shape(swallows: matcher.canSwallow || holdsSwallowedKey, seesMouseDown: matcher.wantsMouseDown)
    }

    private func receive(_ type: CGEventType, _ event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            tapWasDisabled()
            return false
        }
        guard let input = system.parse(type, event) else { return false }
        let output = matcher.handle(input)
        report(output.events)
        if tap?.shape != wantedShape { CFRunLoopStop(CFRunLoopGetCurrent()) }
        return output.swallow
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
        let keysDown = matcher.keysOfInterest.filter { system.isKeyDown($0.rawValue) }
        report(matcher.resync(held: HeldModifiers(modifierKeysDown: Set(modifiersDown)), keysDown: keysDown, at: system.now()))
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
            return
        }
        // The timer runs on the wall clock, so it can fire a moment before the deadline on the event clock.
        report(matcher.advance(to: max(deadline, system.now())))
    }
}

struct EventTap {
    var enable: () -> Void
    var isEnabled: () -> Bool
    var remove: () -> Void
}

extension EventTap {
    static func live(options: CGEventTapOptions, mask: CGEventMask, receive: @escaping (CGEventType, CGEvent) -> Bool) -> EventTap? {
        let receiver = Unmanaged.passRetained(Receiver(receive))
        guard let port = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: options,
            eventsOfInterest: mask,
            callback: { _, type, event, receiver in
                guard let receiver else { return Unmanaged.passUnretained(event) }
                let receive = Unmanaged<Receiver>.fromOpaque(receiver).takeUnretainedValue().receive
                let drops = autoreleasepool { receive(type, event) }
                return drops ? nil : Unmanaged.passUnretained(event)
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
        let receive: (CGEventType, CGEvent) -> Bool

        init(_ receive: @escaping (CGEventType, CGEvent) -> Bool) {
            self.receive = receive
        }
    }
}

struct DisableLimit {
    private var recent: [TimeInterval] = []

    mutating func allowsDisable(at time: TimeInterval) -> Bool {
        recent = recent.filter { time - $0 < 10 } + [time]
        return recent.count <= 3
    }
}

private extension ModifierKey {
    var keyCode: CGKeyCode { Self.keyCodes[self]! }

    private static let keyCodes = Dictionary(
        uniqueKeysWithValues: (CGKeyCode.min...0x7F).compactMap { code in ModifierKey(keyCode: code).map { ($0, code) } }
    )
}
