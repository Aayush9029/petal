import AnalyticsClient
import Foundation
import KeyboardClient
import KeyboardShortcuts
import Shared
import ShortcutClient
import UI

extension AppModel {
    struct RecordingSession {
        let id: UUID
        let model: ModelOption
        var captureStarted: Date?
    }

    enum RecordingShortcut {
        case idle
        case pressed(Date)
        case latched
        case stopArmed
    }

    enum RecordingEnd: Equatable {
        case transcribe
        case send
        case cancel
    }

    enum RecordingTransition: Equatable {
        case starting(RecordingEnd?)
        case ending
    }

    private enum RecordingTrigger: Equatable {
        case shortcut(pressedAt: Date)
        case deepLink
    }

    var isRecordingLifecycleBusy: Bool {
        recordingTransition != nil || isTranscribingDroppedFile || isProcessing
    }

    private var isStartingRecording: Bool {
        if case .starting = recordingTransition { return true }
        return false
    }

    func pushToTalkKeyDown(at time: Date) async {
        if cancelConfirmationTimerTask != nil {
            dismissCancelRecordingConfirmation()
        }
        guard hasCompletedSetup else {
            menuTransientMessage = "Finish setup to record"
            beginOnboardingFlow()
            showOnboardingWindow()
            return
        }
        switch recordingShortcut {
        case .idle:
            await startRecording(.shortcut(pressedAt: time))
        case .latched:
            recordingShortcut = .stopArmed
        case .pressed, .stopArmed:
            break
        }
    }

    func pushToTalkKeyUp(at time: Date) async {
        switch recordingShortcut {
        case .idle, .latched:
            break
        case _ where cancelConfirmationTimerTask != nil:
            recordingShortcut = .latched
        case let .pressed(start) where shortcutActivation.keepsRecordingRunning(
            afterHolding: time.timeIntervalSince(start),
            holdDuration: pushToTalkThreshold
        ):
            recordingShortcut = .latched
            menuTransientMessage = nil
        case .pressed, .stopArmed:
            await endRecording(.transcribe)
        }
    }

    func pushToTalkAbandoned() async {
        switch recordingShortcut {
        case .pressed:
            await endRecording(.cancel)
        case .stopArmed:
            recordingShortcut = .latched
        case .idle, .latched:
            break
        }
    }

    func startRecordingFromDeepLink() async {
        await startRecording(.deepLink)
    }

    func stopRecordingFromDeepLink() async {
        guard sessionState == .recording || isStartingRecording else {
            logClient.debug("AppModel", "Deep link stop ignored: no active recording")
            return
        }
        logClient.debug("AppModel", "Stopping recording from deep link")
        await endRecording(.transcribe)
    }

    func toggleRecordingFromDeepLink() async {
        if sessionState == .recording || isStartingRecording {
            await stopRecordingFromDeepLink()
        } else {
            await startRecordingFromDeepLink()
        }
    }

    private func startRecording(_ trigger: RecordingTrigger) async {
        guard !isRecordingLifecycleBusy, sessionState != .recording else {
            if trigger == .deepLink {
                logClient.debug("AppModel", "Deep link start ignored: recording lifecycle busy")
            }
            return
        }

        recordingTransition = .starting(nil)
        recordingShortcut = switch trigger {
        case let .shortcut(pressedAt): .pressed(pressedAt)
        case .deepLink: .latched
        }
        cancelAccessibilityFollowUp()
        await prepareAndStartRecording(trigger, model: selectedModelOption)
        guard case let .starting(end) = recordingTransition else { return }
        recordingTransition = nil
        guard sessionState == .recording else {
            recordingShortcut = .idle
            return
        }
        if let end { await endRecording(end) }
    }

    private func prepareAndStartRecording(_ trigger: RecordingTrigger, model: ModelOption?) async {
        do {
            guard let model else { throw AppTranscriptionError.pipelineUnavailable }
            if trigger == .deepLink {
                guard await prepareDeepLinkModel(model) else { return }
                await refreshPermissionStatusAsync()
            }

            if !microphoneAuthorized, !(trigger == .deepLink && Self.isRunningUnattendedE2E) {
                await microphonePermissionButtonTapped()
                guard microphoneAuthorized else {
                    if trigger == .deepLink {
                        logClient.debug("AppModel", "Deep link start aborted: microphone permission denied")
                    } else {
                        sessionState = .error("Microphone permission denied")
                        menuTransientMessage = "Turn on microphone access"
                        await floatingCapsuleClient.showError("Microphone denied")
                        await hideCapsuleAfterDelay()
                    }
                    return
                }
            }

            guard !Task.isCancelled else { return }
            let session = RecordingSession(id: uuid(), model: model)
            recordingSession = session
            await startPlaybackDuckingIfNeeded()
            if trigger == .deepLink {
                try await startCaptureWithTimeout(session)
                menuTransientMessage = nil
            } else {
                try await startAudioCapture(session)
            }
            recordingSession?.captureStarted = now
            sessionState = .recording
            startGPUKeepWarmIfNeeded(for: session.model)
            prepareCleanupModelIfNeeded()
            recordRecordingStarted(trigger == .deepLink ? .deepLink : .shortcut)
            let message = trigger == .deepLink ? "Recording started from deep link" : "Recording started"
            logClient.debug("AppModel", message)
            Task { await soundClient.play(.recordingStarted) }
            await showRecordingCapsule()
        } catch {
            stopGPUKeepWarm()
            recordingSession = nil
            if error is CancellationError {
                sessionState = .idle
            } else {
                sessionState = .error(error.localizedDescription)
                let prefix = trigger == .deepLink ? "Deep link start failed" : "Recording failed to start"
                logClient.debug("AppModel", "\(prefix): \(error.localizedDescription)")
                await floatingCapsuleClient.showError("Recording failed")
            }
            await audioClient.cancelRecording()
            await cancelStreamingTranscription()
            await playbackDuckingClient.stopDucking()
            if case .error = sessionState { await hideCapsuleAfterDelay() }
        }
    }

    private func recordRecordingStarted(_ trigger: AnalyticsEvent.RecordingTrigger) {
        let audioClient = audioClient
        let analyticsClient = analyticsClient
        Task {
            analyticsClient.track(.recordingStarted(inputKind: await audioClient.activeInputKind(), trigger: trigger))
        }
    }

    private func prepareDeepLinkModel(_ model: ModelOption) async -> Bool {
        if !modelDownloadViewModel.isModelDownloaded(model) {
            menuTransientMessage = "Preparing \(model.displayName)…"
            await modelDownloadViewModel.downloadModel(model)
            menuTransientMessage = nil
            guard modelDownloadViewModel.isModelDownloaded(model) else {
                let reason = modelDownloadViewModel.lastError ?? "Model download did not complete."
                logClient.error("AppModel", "Deep link setup download failed: \(reason)")
                return false
            }
        }

        if !hasCompletedSetup || onboardingModel != nil {
            await finishOnboarding()
        }

        await warmModelTask(model)
        menuTransientMessage = nil
        return true
    }

    private func startAudioCapture(_ session: RecordingSession) async throws {
        try Task.checkCancellation()
        let levelHandler: @Sendable (Double) -> Void = { [weak self] level in
            Task { @MainActor [weak self] in
                guard let self, recordingSession?.id == session.id, sessionState == .recording, recordingTransition != .ending else { return }
                currentLevel = level
                await floatingCapsuleClient.updateLevel(level)
            }
        }
        if session.model.supportsStreamingTranscription {
            let audio = try await audioClient.startStreamingRecording(levelHandler)
            try Task.checkCancellation()
            let client = transcriptionClient
            streamingTask = Task { [weak self] in
                try await client.transcribeStream(audio, session.model) { [weak self] text in
                    await self?.streamingTranscriptDidUpdate(text, sessionID: session.id)
                }
            }
        } else {
            try await audioClient.startRecording(levelHandler)
            try Task.checkCancellation()
        }
    }

    private func startCaptureWithTimeout(_ session: RecordingSession) async throws {
        // Core Audio startup can ignore cancellation. A task group would wait for it past the deadline.
        let (result, completion) = AsyncThrowingStream<Void, any Error>.makeStream()
        let capture = Task {
            do {
                try await startAudioCapture(session)
                completion.finish()
            } catch {
                completion.finish(throwing: error)
            }
        }
        let deadline = Task {
            try await clock.sleep(for: .seconds(Self.deepLinkStartTimeoutSeconds))
            completion.finish(throwing: DeepLinkStartError())
        }
        defer {
            deadline.cancel()
            capture.cancel()
        }
        for try await _ in result {}
        try Task.checkCancellation()
    }

    private func streamingTranscriptDidUpdate(_ text: String, sessionID: UUID) async {
        guard recordingSession?.id == sessionID, sessionState == .recording, recordingTransition != .ending, !Task.isCancelled else { return }
        await floatingCapsuleClient.updateLiveTranscript(showLiveTranscript ? text : "")
    }

    func cancelStreamingTranscription() async {
        let task = streamingTask
        streamingTask = nil
        task?.cancel()
        _ = await task?.result
    }

    func startGPUKeepWarmIfNeeded(for model: ModelOption) {
        stopGPUKeepWarm()
        guard !isPreviewMode, model == .cohereTranscribe2Nano else { return }
        let client = transcriptionClient
        gpuKeepWarmTask = Task { [clock] in
            while !Task.isCancelled {
                await client.keepWarm(model)
                do {
                    try await clock.sleep(for: .milliseconds(200))
                } catch {
                    return
                }
            }
        }
    }

    func stopGPUKeepWarm() {
        gpuKeepWarmTask?.cancel()
        gpuKeepWarmTask = nil
    }

    private func endRecording(_ action: RecordingEnd) async {
        stopGPUKeepWarm()
        recordingShortcut = .idle
        if case .starting(nil) = recordingTransition {
            recordingTransition = .starting(action)
            return
        }
        guard recordingTransition == nil, sessionState == .recording, let session = recordingSession else { return }
        recordingTransition = .ending
        defer {
            recordingSession = nil
            recordingTransition = nil
        }
        clearCancelRecordingConfirmation()
        sendNowChordStart = nil
        if let captureStarted = session.captureStarted {
            analyticsClient.track(.recordingStopped(
                durationSeconds: now.timeIntervalSince(captureStarted),
                outcome: action == .cancel ? .cancelled : .transcribed
            ))
        }
        switch action {
        case .transcribe, .send:
            await stopRecordingAndTranscribe(session, sendsAfterPaste: action == .send)
        case .cancel:
            await discardRecording(because: "Recording canceled")
        }
    }

    func discardRecording(because reason: String) async {
        await audioClient.cancelRecording()
        await cancelStreamingTranscription()
        sessionState = .idle
        menuTransientMessage = nil
        await playbackDuckingClient.stopDucking()
        await floatingCapsuleClient.hide()
        logClient.debug("AppModel", reason)
    }

    func serveShortcuts() {
        guard !isPreviewMode else { return }
        let trigger = shortcutSuspensions > 0 ? nil : ShortcutAction.dictate.acceptedTrigger(in: pushToTalkShortcut)
        shortcutClient.serve(trigger.map { [.dictate: $0] } ?? [:], accessibilityAuthorized)
    }

    func shortcutRecorded() {
        guard !isPreviewMode else { return }
        pasteShortcut.yield(to: pushToTalkShortcut)
        serveShortcuts()
    }

    func suspendShortcuts() -> ShortcutSuspension {
        guard !isPreviewMode else { return ShortcutSuspension {} }
        shortcutSuspensions += 1
        if shortcutSuspensions == 1 { pasteShortcut.setEnabled(false) }
        serveShortcuts()
        return ShortcutSuspension { [weak self] in
            guard let self else { return }
            shortcutSuspensions -= 1
            serveShortcuts()
            if shortcutSuspensions == 0 { pasteShortcut.setEnabled(true) }
        }
    }

    func listenForShortcutEvents() {
        let events = shortcutClient.events()
        shortcutEventsTask = Task { [weak self] in
            for await event in events {
                Task { await self?.handleShortcutEvent(event) }
            }
        }
    }

    func listenForAudioInterruptions() {
        let interruptions = audioClient.interruptions()
        audioInterruptionsTask = Task { [weak self] in
            for await _ in interruptions {
                await self?.audioInputInterrupted()
            }
        }
    }

    func audioInputInterrupted() async {
        guard recordingSession != nil, sessionState == .recording, recordingTransition != .ending else { return }
        logClient.error("AppModel", "The microphone stopped during a recording")
        await endRecording(.transcribe)
    }

    func hideLiveTranscript() async {
        await floatingCapsuleClient.updateLiveTranscript("")
    }

    private func handleShortcutEvent(_ event: ShortcutEvent) async {
        switch event {
        case let .pressed(.dictate, time): await pushToTalkKeyDown(at: time)
        case let .released(.dictate, time): await pushToTalkKeyUp(at: time)
        case .abandoned(.dictate): await pushToTalkAbandoned()
        }
    }

    func listenForPasteLastTranscriptionShortcut() {
        guard !isPreviewMode else { return }
        pasteLastTranscriptionTask = Task { [weak self] in
            for await _ in KeyboardShortcuts.events(.keyDown, for: .pasteLastTranscription) {
                await self?.pasteLastTranscriptionKeyDown()
            }
        }
    }

    private func pasteLastTranscriptionKeyDown() async {
        guard sessionState != .recording, !isRecordingLifecycleBusy, let lastTranscript else { return }
        if await pasteClient.paste(lastTranscript, restoreClipboardAfterPaste) == .copiedOnly {
            await postPasteFallbackNotification()
        }
    }

    func registerKeyboardMonitor() {
        guard !isPreviewMode else { return }
        keyboardClient.start { [weak self] keyPress in
            self?.shouldConsumeKeyPress(keyPress) ?? false
        }
    }

    private func shouldConsumeKeyPress(_ keyPress: KeyPress) -> Bool {
        guard sessionState == .recording, recordingTransition != .ending else { return false }
        if cancelConfirmationTimerTask != nil {
            guard keyPress == .character("y") else { return false }
            recordingEndHandler(.cancel)()
            return true
        }

        let chordStart = sendNowChordStart
        sendNowChordStart = nil
        switch keyPress {
        case .control("x"):
            sendNowChordStart = now
        case .control("s") where chordStart.map({ now.timeIntervalSince($0) <= 1.5 }) == true:
            recordingEndHandler(.send)()
        case .escape:
            presentCancelRecordingConfirmation()
        default:
            return false
        }
        return true
    }

    private func presentCancelRecordingConfirmation() {
        cancelConfirmationTimerTask?.cancel()
        cancelConfirmationTimerTask = Task { [weak self, clock] in
            guard !Task.isCancelled else { return }
            await self?.floatingCapsuleClient.showCancelConfirmation()
            do {
                try await clock.sleep(for: FloatingCapsuleState.cancelConfirmationTimeout)
            } catch {
                return
            }
            self?.dismissCancelRecordingConfirmation()
        }
    }

    private func clearCancelRecordingConfirmation() {
        cancelConfirmationTimerTask?.cancel()
        cancelConfirmationTimerTask = nil
    }

    private func dismissCancelRecordingConfirmation() {
        clearCancelRecordingConfirmation()
        guard sessionState == .recording, recordingTransition != .ending else { return }
        let sessionID = recordingSession?.id
        Task {
            guard sessionState == .recording, recordingTransition != .ending, recordingSession?.id == sessionID else { return }
            await showRecordingCapsule()
        }
    }

    private func recordingEndHandler(_ action: RecordingEnd) -> @Sendable () -> Void {
        let sessionID = recordingSession?.id
        return { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, sessionID != nil, recordingSession?.id == sessionID else { return }
                await endRecording(action)
            }
        }
    }

    private func showRecordingCapsule() async {
        await floatingCapsuleClient.showRecording(recordingEndHandler(.transcribe), recordingEndHandler(.cancel))
    }

    private func startPlaybackDuckingIfNeeded() async {
        guard duckSystemAudioDuringRecording else { return }
        do {
            try await playbackDuckingClient.startDucking()
        } catch {
            logClient.error("AppModel", "System audio ducking failed: \(error.localizedDescription)")
        }
    }
}

private struct DeepLinkStartError: LocalizedError {
    var errorDescription: String? {
        "Timed out after \(Int(AppModel.deepLinkStartTimeoutSeconds))s waiting for audio capture to start."
    }
}
