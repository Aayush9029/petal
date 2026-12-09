import AppKit
import Dependencies
import Observation
import Shared

@MainActor
@Observable
final class ShortcutCapture {
    enum Phase: Equatable {
        case idle
        case listening(ShortcutRecording)
        case confirmed

        var isListening: Bool {
            if case .listening = self { true } else { false }
        }
    }

    private(set) var phase = Phase.idle

    @ObservationIgnored private var monitor: Any?
    @ObservationIgnored private var suspension: ShortcutSuspension?
    @ObservationIgnored private var store: ((ShortcutTrigger) -> Void)?
    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private var poll: Task<Void, Never>?
    @ObservationIgnored private var endingKeyCode: UInt16?
    @ObservationIgnored @Dependency(\.shortcutClient.keysDown) private var keysDown
    @ObservationIgnored @Dependency(\.continuousClock) private var clock

    var isListening: Bool { phase.isListening }

    func begin(for action: ShortcutAction, suspend: () -> ShortcutSuspension?, store: @escaping (ShortcutTrigger) -> Void) {
        guard !isListening else { return }
        removeMonitorAndEndPause()
        suspension = suspend()
        self.store = store
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged, .systemDefined]) { [weak self] event in
            guard let self else { return event }
            return handle(event)
        }
        apply(ShortcutRecording(action: action, keysDown: keysDown()))
        poll = Task { [weak self, clock] in
            while (try? await clock.sleep(for: .milliseconds(10))) != nil, !Task.isCancelled, let self {
                self.pollKeyboard()
            }
        }
    }

    func cancel() {
        if isListening { enter(.idle) }
        removeMonitorAndEndPause()
    }

    func handle(_ event: NSEvent) -> NSEvent? {
        guard case var .listening(recording) = phase else { return swallowEndingKey(event) }
        guard let input = InputEvent(event) else { return event }
        recording.handle(input, keysDown: keysDown())
        apply(recording, endedBy: event)
        return recording.status == .tabbedAway ? event : nil
    }

    func advance(to time: TimeInterval) {
        guard case var .listening(recording) = phase else { return }
        recording.advance(to: time, keysDown: keysDown())
        apply(recording)
    }

    func pollKeyboard() {
        let keysDown = keysDown()
        guard case var .listening(recording) = phase else { return }
        let before = recording
        recording.observe(keysDown: keysDown)
        if recording != before { apply(recording) }
    }

    private func apply(_ recording: ShortcutRecording, endedBy event: NSEvent? = nil) {
        switch recording.status {
        case .listening:
            enter(.listening(recording))
            guard let deadline = recording.nextDeadline else { return }
            let wait = deadline - ProcessInfo.processInfo.systemUptime
            timer = Task { [weak self, clock] in
                guard (try? await clock.sleep(for: .seconds(max(0, wait)))) != nil else { return }
                // The uptime clock stops while the Mac sleeps and the task's clock does not, so the uptime can still be short of the deadline.
                self?.advance(to: max(deadline, ProcessInfo.processInfo.systemUptime))
            }
        case let .recorded(trigger):
            store?(trigger)
            enter(.confirmed)
            timer = Task { [weak self, clock] in
                guard (try? await clock.sleep(for: .seconds(1.5))) != nil else { return }
                self?.endConfirmation()
            }
            finishListening(endedBy: event)
        case .cancelled:
            enter(.idle)
            finishListening(endedBy: event)
        case .tabbedAway:
            enter(.idle)
            removeMonitorAndEndPause()
        }
    }

    private func enter(_ next: Phase) {
        timer?.cancel()
        timer = nil
        if !next.isListening {
            poll?.cancel()
            poll = nil
        }
        phase = next
    }

    private func endConfirmation() {
        if phase == .confirmed { enter(.idle) }
    }

    private func finishListening(endedBy event: NSEvent?) {
        store = nil
        if let event, event.type == .keyDown {
            endingKeyCode = event.keyCode
        } else {
            removeMonitorAndEndPause()
        }
    }

    private func swallowEndingKey(_ event: NSEvent) -> NSEvent? {
        guard let endingKeyCode else { return event }
        switch event.type {
        case .keyDown where event.keyCode == endingKeyCode && event.isARepeat:
            return nil
        case .keyUp where event.keyCode == endingKeyCode:
            removeMonitorAndEndPause()
            return nil
        case .keyDown:
            removeMonitorAndEndPause()
            return event
        default:
            return event
        }
    }

    private func removeMonitorAndEndPause() {
        endingKeyCode = nil
        store = nil
        if let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
        suspension?.end()
        suspension = nil
    }

    isolated deinit {
        timer?.cancel()
        removeMonitorAndEndPause()
    }
}
