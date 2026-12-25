import AppKit
import Dependencies
import DependenciesMacros
import Observation
import QuartzCore
import Shared
import SwiftUI
import UI

@DependencyClient
public struct FloatingCapsuleClient: Sendable {
    public var showRecording: @Sendable (
        @escaping @Sendable () -> Void,
        @escaping @Sendable () -> Void
    ) async -> Void = { _, _ in }
    public var showTrimming: @Sendable () async -> Void = {}
    public var showSpeeding: @Sendable () async -> Void = {}
    public var updateLevel: @Sendable (Double) async -> Void = { _ in }
    public var updateLiveTranscript: @Sendable (String) async -> Void = { _ in }
    public var showTranscribing: @Sendable () async -> Void = {}
    public var updateTranscriptionProgress: @Sendable (Double) async -> Void = { _ in }
    public var showRefining: @Sendable () async -> Void = {}
    public var showCancelConfirmation: @Sendable () async -> Void = {}
    public var showCopiedToClipboard: @Sendable () async -> Void = {}
    public var showNoSpeech: @Sendable () async -> Void = {}
    public var showAccessibilityPrompt: @Sendable (@escaping @Sendable () -> Void) async -> Void = { _ in }
    public var showAccessibilityEnabled: @Sendable () async -> Void = {}
    public var showError: @Sendable (String) async -> Void = { _ in }
    public var hide: @Sendable () async -> Void = {}
}

extension FloatingCapsuleClient: DependencyKey {
    public static var liveValue: Self {
        return Self(
            showRecording: { onTranscribe, onCancel in
                await LiveFloatingCapsuleRuntime.shared.showRecording(onTranscribe: onTranscribe, onCancel: onCancel)
            },
            showTrimming: {
                await LiveFloatingCapsuleRuntime.shared.showTrimming()
            },
            showSpeeding: {
                await LiveFloatingCapsuleRuntime.shared.show(.speeding)
            },
            updateLevel: { level in
                await LiveFloatingCapsuleRuntime.shared.updateLevel(level)
            },
            updateLiveTranscript: { text in
                await LiveFloatingCapsuleRuntime.shared.updateLiveTranscript(text)
            },
            showTranscribing: {
                await LiveFloatingCapsuleRuntime.shared.showTranscribing()
            },
            updateTranscriptionProgress: { progress in
                await LiveFloatingCapsuleRuntime.shared.updateTranscriptionProgress(progress)
            },
            showRefining: {
                await LiveFloatingCapsuleRuntime.shared.show(.refining)
            },
            showCancelConfirmation: {
                await LiveFloatingCapsuleRuntime.shared.showCancelConfirmation()
            },
            showCopiedToClipboard: {
                await LiveFloatingCapsuleRuntime.shared.show(.copiedToClipboard)
            },
            showNoSpeech: {
                await LiveFloatingCapsuleRuntime.shared.show(.noSpeech)
            },
            showAccessibilityPrompt: { onTap in
                await LiveFloatingCapsuleRuntime.shared.showAccessibilityPrompt(onTap: onTap)
            },
            showAccessibilityEnabled: {
                await LiveFloatingCapsuleRuntime.shared.showAccessibilityEnabled()
            },
            showError: { message in
                await LiveFloatingCapsuleRuntime.shared.showError(message)
            },
            hide: {
                await LiveFloatingCapsuleRuntime.shared.hide()
            }
        )
    }
}

extension FloatingCapsuleClient: TestDependencyKey {
    public static var testValue: Self {
        Self(
            showRecording: { _, _ in },
            showTrimming: {},
            showSpeeding: {},
            updateLevel: { _ in },
            updateLiveTranscript: { _ in },
            showTranscribing: {},
            updateTranscriptionProgress: { _ in },
            showRefining: {},
            showCancelConfirmation: {},
            showCopiedToClipboard: {},
            showNoSpeech: {},
            showAccessibilityPrompt: { _ in },
            showAccessibilityEnabled: {},
            showError: { _ in },
            hide: {}
        )
    }
}

public extension DependencyValues {
    var floatingCapsuleClient: FloatingCapsuleClient {
        get { self[FloatingCapsuleClient.self] }
        set { self[FloatingCapsuleClient.self] = newValue }
    }
}

@MainActor
private final class LiveFloatingCapsuleRuntime: NSObject {
    static let shared = LiveFloatingCapsuleRuntime()

    private let state = FloatingCapsuleState()
    private let panel: NSPanel
    private var preferredScreen: NSScreen?
    private var mouseMonitors: [Any] = []
    private var deferredScreenFollowTask: Task<Void, Never>?
    private var orderOutTask: Task<Void, Never>?
    @Shared(.floatingCapsuleBackgroundStyle) private var backgroundStyle

    override init() {
        let contentView = FloatingCapsuleView(state: state)
        let hostingController = NSHostingController(rootView: contentView)
        // `resizePanel` sets the size.
        hostingController.sizingOptions = []

        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 52),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )

        panel.contentViewController = hostingController
        panel.level = .floating
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        panel.acceptsMouseMovedEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        self.panel = panel
        super.init()
        startFollowingActiveScreen()
        startObservingHitRegion()
    }

    func showRecording(
        onTranscribe: @escaping @Sendable () -> Void,
        onCancel: @escaping @Sendable () -> Void
    ) {
        if state.phase != .confirmCancel { state.liveTranscript = "" }
        state.cancelCountdownActive = false
        state.onAccessibilityTapped = nil
        state.onRecordingTapped = onTranscribe
        state.onCancelRecordingTapped = onCancel
        state.phase = .recording
        showWindowIfNeeded()
    }

    func showTrimming() {
        state.onRecordingTapped = nil
        state.onCancelRecordingTapped = nil
        show(.trimming)
    }

    func show(_ phase: FloatingCapsuleState.Phase) {
        playHapticForPhaseChange(to: phase)
        state.phase = phase
        showWindowIfNeeded()
    }

    func updateLevel(_ level: Double) {
        state.level = level
    }

    func updateLiveTranscript(_ text: String) {
        guard text.isEmpty || state.phase == .recording || state.phase == .confirmCancel else { return }
        state.liveTranscript = text
        resizePanel()
    }

    func showTranscribing() {
        state.transcriptionProgress = 0
        show(.transcribing)
    }

    func updateTranscriptionProgress(_ progress: Double) {
        let clamped = min(max(progress, 0), 1)
        state.transcriptionProgress = max(state.transcriptionProgress, clamped)
    }

    func showCancelConfirmation() {
        state.cancelCountdownActive = false
        state.phase = .confirmCancel
        showWindowIfNeeded()
        // Trigger on next run loop so SwiftUI sees the change from false → true
        DispatchQueue.main.async { [state] in
            state.cancelCountdownActive = true
        }
    }

    func showAccessibilityPrompt(onTap: @escaping @Sendable () -> Void) {
        state.onRecordingTapped = nil
        state.onCancelRecordingTapped = nil
        state.onAccessibilityTapped = onTap
        state.phase = .accessibilityPrompt
        showWindowIfNeeded()
    }

    func showAccessibilityEnabled() {
        state.phase = .accessibilityEnabled
        showWindowIfNeeded()
    }

    func showError(_ message: String) {
        state.phase = .error(message)
        showWindowIfNeeded()
    }

    func hide() {
        let dismissDuration = FloatingCapsuleLayout.dismissDuration(
            style: backgroundStyle,
            reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        )
        playHapticForPhaseChange(to: .hidden)
        state.phase = .hidden
        state.liveTranscript = ""
        state.level = 0
        state.transcriptionProgress = 0
        state.cancelCountdownActive = false
        state.onRecordingTapped = nil
        state.onCancelRecordingTapped = nil
        state.onAccessibilityTapped = nil
        orderOutTask?.cancel()
        guard dismissDuration > 0, panel.isVisible else {
            removePanel()
            return
        }
        updateMousePassThrough()
        orderOutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(dismissDuration))
            guard !Task.isCancelled, let self, self.state.phase == .hidden else { return }
            self.removePanel()
        }
    }

    private func removePanel() {
        panel.orderOut(nil)
        mouseMonitors.forEach(NSEvent.removeMonitor)
        mouseMonitors = []
    }

    private func playHapticForPhaseChange(to phase: FloatingCapsuleState.Phase) {
        let wasProcessing = Self.isProcessing(state.phase)
        let isProcessing = Self.isProcessing(phase)
        let pattern: NSHapticFeedbackManager.FeedbackPattern
        switch (wasProcessing, isProcessing) {
        case (false, true):
            pattern = .levelChange
        case (true, false) where phase == .hidden || phase == .copiedToClipboard || phase == .noSpeech:
            pattern = .generic
        default:
            return
        }
        NSHapticFeedbackManager.defaultPerformer.perform(pattern, performanceTime: .now)
    }

    private static func isProcessing(_ phase: FloatingCapsuleState.Phase) -> Bool {
        switch phase {
        case .trimming, .speeding, .transcribing, .refining: true
        default: false
        }
    }

    private func resizePanel() {
        let size = FloatingCapsuleLayout.panelSize(
            style: backgroundStyle,
            showsLiveTranscript: state.showsLiveTranscript
        )
        guard panel.frame.size != size else { return }
        panel.setContentSize(size)
        positionPanel(on: preferredScreen ?? NSScreen.main)
    }

    private func showWindowIfNeeded() {
        orderOutTask?.cancel()
        orderOutTask = nil
        panel.hasShadow = FloatingCapsuleLayout.usesWindowShadow(style: backgroundStyle)
        resizePanel()
        let screen = screenAtMouseLocation() ?? preferredScreen ?? NSScreen.main
        preferredScreen = screen
        positionPanel(on: screen)
        panel.orderFrontRegardless()
        startMouseMonitors()
        updateMousePassThrough()
    }

    private func updateMousePassThrough() {
        guard panel.isVisible, state.phase != .hidden, let region = state.hitRegion,
              let contentView = panel.contentView
        else {
            panel.ignoresMouseEvents = true
            return
        }
        let point = panel.convertPoint(fromScreen: NSEvent.mouseLocation)
        let flipped = CGPoint(x: point.x, y: contentView.bounds.height - point.y)
        let ignores = !region.contains(flipped)
        if panel.ignoresMouseEvents != ignores {
            panel.ignoresMouseEvents = ignores
        }
    }

    /// A global monitor wakes Petal for each mouse move in every app, so the monitors live only while the capsule is on screen.
    private func startMouseMonitors() {
        guard mouseMonitors.isEmpty else { return }
        let moveEvents: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged, .rightMouseDragged]
        let focusEvents: NSEvent.EventTypeMask = [
            .leftMouseDown,
            .leftMouseUp,
            .rightMouseDown,
            .rightMouseUp,
            .otherMouseDown,
            .otherMouseUp,
        ]
        mouseMonitors = [
            NSEvent.addGlobalMonitorForEvents(matching: moveEvents) { [weak self] _ in
                MainActor.assumeIsolated { self?.updateMousePassThrough() }
            },
            NSEvent.addLocalMonitorForEvents(matching: moveEvents) { [weak self] event in
                self?.updateMousePassThrough()
                return event
            },
            NSEvent.addGlobalMonitorForEvents(matching: focusEvents) { [weak self] _ in
                MainActor.assumeIsolated { self?.mouseFocusDidChange() }
            },
            NSEvent.addLocalMonitorForEvents(matching: focusEvents) { [weak self] event in
                self?.mouseFocusDidChange()
                return event
            },
        ].compactMap(\.self)
    }

    private func startObservingHitRegion() {
        withObservationTracking {
            _ = state.hitRegion
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.updateMousePassThrough()
                self?.startObservingHitRegion()
            }
        }
    }

    private func startFollowingActiveScreen() {
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(activeApplicationDidChange),
            name: NSWorkspace.didActivateApplicationNotification,
            object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(activeSpaceDidChange),
            name: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(screenConfigurationDidChange),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )
    }

    private func mouseFocusDidChange() {
        moveToScreenAtMouseLocation()

        deferredScreenFollowTask?.cancel()
        deferredScreenFollowTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(80))
            guard !Task.isCancelled else { return }
            self?.moveToScreenAtMouseLocation()
        }
    }

    private func moveToScreenAtMouseLocation() {
        guard let screen = screenAtMouseLocation() else { return }
        preferredScreen = screen
        guard panel.isVisible else { return }
        positionPanel(on: screen)
    }

    @objc private func activeApplicationDidChange() {
        Task { @MainActor [weak self] in
            await Task.yield()
            guard let self else { return }
            let screen = self.screenAtMouseLocation() ?? NSScreen.main
            self.preferredScreen = screen
            guard self.panel.isVisible else { return }
            self.positionPanel(on: screen, animated: true)
        }
    }

    @objc private func activeSpaceDidChange() {
        Task { @MainActor [weak self] in
            await Task.yield()
            guard let self else { return }
            let screen = self.screenAtMouseLocation() ?? self.preferredScreen ?? NSScreen.main
            self.preferredScreen = screen
            guard self.panel.isVisible else { return }
            self.positionPanel(on: screen)
            self.panel.orderFrontRegardless()
        }
    }

    @objc private func screenConfigurationDidChange() {
        preferredScreen = screenAtMouseLocation() ?? NSScreen.main
        guard panel.isVisible else { return }
        positionPanel(on: preferredScreen)
    }

    private func screenAtMouseLocation() -> NSScreen? {
        let mouseLocation = NSEvent.mouseLocation
        return NSScreen.screens.first { $0.frame.contains(mouseLocation) }
    }

    private func positionPanel(on screen: NSScreen?, animated: Bool = false) {
        guard let screen else { return }
        let visibleFrame = screen.visibleFrame
        let x = visibleFrame.midX - panel.frame.width / 2
        let y = visibleFrame.minY + FloatingCapsuleLayout.bottomOffset(style: backgroundStyle)
        let origin = NSPoint(x: x, y: y)

        guard animated else {
            panel.setFrameOrigin(origin)
            return
        }

        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.2
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            panel.animator().setFrameOrigin(origin)
        }
    }
}
