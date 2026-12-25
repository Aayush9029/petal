import AudioClient
import Carbon.HIToolbox
import CustomDump
import DependenciesTestSupport
import DownloadClient
import FloatingCapsuleClient
import Foundation
import HistoryClient
import KeyboardClient
import KeyboardShortcuts
import LogClient
import PasteClient
import PermissionsClient
import Shared
import ShortcutClient
import SoundClient
import Synchronization
import SystemContextClient
import Testing
import TranscriptionClient
@testable import AppFeature

@MainActor
@Suite(.dependencies, .timeLimit(.minutes(1)))
struct AppFeatureRecordingTests {
    @Test
    func `releasing a held shortcut during the permission prompt still transcribes the intended model once`() async {
        let permission = AsyncGate()
        let capturedModels = Mutex<[ModelOption]>([])
        let starts = Mutex(0)
        let capture = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let model = makeModel {
            $0.continuousClock = ImmediateClock()
            $0.permissionsClient.requestMicrophonePermission = {
                await permission.wait()
                return true
            }
            $0.audioClient.startRecording = { _ in starts.withLock { $0 += 1 } }
            $0.audioClient.isRecording = { true }
            $0.audioClient.stopRecording = { capture }
            $0.systemContextClient.focusedApp = { nil }
            $0.transcriptionClient.audioDurationSeconds = { _ in 1 }
            $0.transcriptionClient.transcribe = { _, option, _ in
                capturedModels.withLock { $0.append(option) }
                return ""
            }
            $0.historyClient.save = { _, _, _ in false }
        }

        let pressing = Task { await model.pushToTalkKeyDown(at: pressTime) }
        await permission.waitUntilWaiting()
        await model.handleDeepLink(.start)
        model.selectedModelID = ModelOption.whisperLargeV3Turbo.rawValue
        await model.pushToTalkKeyUp(at: pressTime.addingTimeInterval(2))
        await permission.open()
        await pressing.value

        #expect(starts.withLock { $0 } == 1)
        expectNoDifference(capturedModels.withLock { $0 }, [.defaultOption])
        expectNoDifference(model.selectedModelOption, .whisperLargeV3Turbo)
        expectNoDifference(model.sessionState, .idle)
    }

    @Test
    func `a late partial transcript from the previous recording cannot replace the active one`() async throws {
        typealias PartialTranscript = @Sendable (String) async -> Void
        let callbacks = AsyncStream<PartialTranscript>.makeStream()
        defer { callbacks.continuation.finish() }
        let displayed = Mutex<[String]>([])
        let model = makeModel {
            $0.transcriptionClient.transcribeStream = { _, _, update in
                callbacks.continuation.yield(update)
                return ""
            }
            $0.floatingCapsuleClient.updateLiveTranscript = { text in displayed.withLock { $0.append(text) } }
        }
        model.modelDownloadViewModel.$selectedModelID.withLock { $0 = ModelOption.parakeetUnified06B.rawValue }
        var iterator = callbacks.stream.makeAsyncIterator()
        await model.pushToTalkKeyDown(at: pressTime)
        let previous = try #require(await iterator.next())
        await model.handleDeepLink(.stop)

        await model.pushToTalkKeyDown(at: pressTime.addingTimeInterval(5))
        let current = try #require(await iterator.next())
        await current("current words")
        await previous("stale words")

        expectNoDifference(displayed.withLock { $0 }, ["current words"])
        await model.handleDeepLink(.stop)
    }

    @Test
    func `a deep link timeout is visible while the audio device is still rolling back`() async {
        let clock = TestClock()
        let capture = AsyncGate()
        let rollback = AsyncGate()
        let starts = Mutex(0)
        let model = makeModel {
            $0.continuousClock = clock
            $0.transcriptionClient.prepareModelIfNeeded = { _ in }
            $0.audioClient.startRecording = { _ in
                let attempt = starts.withLock {
                    $0 += 1
                    return $0
                }
                if attempt == 1 { await capture.wait() }
            }
            $0.audioClient.cancelRecording = { await rollback.wait() }
        }

        let start = Task { await model.handleDeepLink(.start) }
        await capture.waitUntilWaiting()
        await clock.advance(by: .seconds(12))
        await rollback.waitUntilWaiting()
        expectNoDifference(model.sessionState, .error("Timed out after 12s waiting for audio capture to start."))
        await model.handleDeepLink(.start)
        #expect(starts.withLock { $0 } == 1)

        start.cancel()
        await capture.open()
        await rollback.open()
        await start.value
        await clock.advance(by: .seconds(3))
        await model.capsuleFollowUpTask?.value
        expectNoDifference(model.sessionState, .idle)
    }

    @Test
    func `an error stays on screen without blocking the next recording, and its end does not hide that recording`() async {
        let clock = TestClock()
        let log = RecordingLog()
        let model = makeMeasuredRecordingModel(log: log, recorded: 1) {
            $0.continuousClock = clock
            $0.logClient.error = { _, _ in }
            $0.transcriptionClient.transcribe = { _, _, _ in throw NoAudio() }
        }
        await model.pushToTalkKeyDown(at: pressTime)
        await model.pushToTalkKeyUp(at: pressTime.addingTimeInterval(3))
        expectNoDifference(model.sessionState, .error(NoAudio().localizedDescription))
        #expect(!log.entries.contains("hide"))

        await model.pushToTalkKeyDown(at: pressTime.addingTimeInterval(4))
        await clock.advance(by: .seconds(5))

        expectNoDifference(model.sessionState, .recording)
        #expect(!log.entries.contains("hide"))
        await model.discardRecording(because: "test end")
    }

    @Test
    func `system audio ducking starts before capture and restores if capture fails`() async {
        struct StartFailure: LocalizedError {
            var errorDescription: String? { "mic unavailable" }
        }

        let events = Mutex<[String]>([])
        let model = makeModel {
            $0.continuousClock = ImmediateClock()
            $0.playbackDuckingClient.startDucking = { events.withLock { $0.append("startDucking") } }
            $0.playbackDuckingClient.stopDucking = { events.withLock { $0.append("stopDucking") } }
            $0.audioClient.startRecording = { _ in
                events.withLock { $0.append("startRecording") }
                throw StartFailure()
            }
            $0.audioClient.cancelRecording = { events.withLock { $0.append("cancelRecording") } }
        }
        model.$duckSystemAudioDuringRecording.withLock { $0 = true }

        await model.pushToTalkKeyDown(at: pressTime)
        await model.capsuleFollowUpTask?.value

        expectNoDifference(events.withLock { $0 }, ["startDucking", "startRecording", "cancelRecording", "stopDucking"])
        expectNoDifference(model.sessionState, .idle)
    }

    @Test
    func `a quick tap delivered late with its true times latches the recording`() async {
        let log = RecordingLog()
        let start = AsyncGate()
        let model = makeRecordingModel(log: log) {
            $0.date.now = pressTime.addingTimeInterval(5)
            $0.audioClient.startRecording = { _ in
                log.append("start")
                await start.wait()
            }
        }

        let pressing = Task { await model.pushToTalkKeyDown(at: pressTime) }
        await start.waitUntilWaiting()
        await model.pushToTalkKeyUp(at: pressTime.addingTimeInterval(0.1))
        await start.open()
        await pressing.value

        expectNoDifference(log.entries, ["start"])
        expectNoDifference(model.sessionState, .recording)
        await model.handleDeepLink(.stop)
    }

    @Test
    func `a held shortcut stops the recording when it is released`() async {
        let log = RecordingLog()
        let model = makeRecordingModel(log: log)

        await model.pushToTalkKeyDown(at: pressTime)
        expectNoDifference(model.sessionState, .recording)
        await model.pushToTalkKeyUp(at: pressTime.addingTimeInterval(3))

        expectNoDifference(log.entries, ["start", "stop"])
        expectNoDifference(model.sessionState, .idle)
    }

    @Test
    func `dictating keeps the old transcription mode, because the cleanup default still reads it`() async {
        let model = makeRecordingModel(log: RecordingLog())
        model.$transcriptionMode.withLock { $0 = .smart }

        await model.pushToTalkKeyDown(at: pressTime)
        await model.pushToTalkKeyUp(at: pressTime.addingTimeInterval(3))

        expectNoDifference(model.transcriptionMode, .smart)
    }

    @Test(arguments: [0.1, 0.29])
    func `a tap in Hold mode records less than 0.3 s and ends as a cancel ends, with no transcription, history entry or error`(recorded: TimeInterval) async {
        let log = RecordingLog()
        let model = makeMeasuredRecordingModel(log: log, recorded: recorded)
        model.$shortcutActivation.withLock { $0 = .hold }

        await model.pushToTalkKeyDown(at: pressTime)
        await model.pushToTalkKeyUp(at: pressTime.addingTimeInterval(0.1))

        expectNoDifference(log.entries, ["start", "stop", "cancel", "unduck", "hide"])
        expectNoDifference(model.sessionState, .idle)
        expectNoDifference(model.menuTransientMessage, nil)
    }

    @Test(arguments: [0.3, 0])
    func `a double tap that records 0.3 s is transcribed, and so is one whose recording length cannot be read`(recorded: TimeInterval) async {
        let log = RecordingLog()
        let model = makeMeasuredRecordingModel(log: log, recorded: recorded)

        await model.pushToTalkKeyDown(at: pressTime)
        await model.pushToTalkKeyUp(at: pressTime.addingTimeInterval(0.05))
        await model.pushToTalkKeyDown(at: pressTime.addingTimeInterval(0.15))
        await model.pushToTalkKeyUp(at: pressTime.addingTimeInterval(0.2))
        await model.capsuleFollowUpTask?.value

        expectNoDifference(log.entries, ["start", "stop", "unduck", "transcribe", "history", "hide"])
        expectNoDifference(model.sessionState, .idle)
    }

    @Test(arguments: [0, 0.29])
    func `a recording stopped before the microphone delivers audio ends as a cancel ends, however long the microphone took to start`(
        captured: TimeInterval
    ) async {
        let log = RecordingLog()
        let time = LockIsolated(pressTime)
        let model = makeMeasuredRecordingModel(log: log, recorded: 1) {
            $0.date = DateGenerator { time.value }
            $0.audioClient.startRecording = { _ in
                log.append("start")
                time.withValue { $0 += 2 }
            }
            $0.audioClient.stopRecording = {
                log.append("stop")
                throw NoAudio()
            }
        }

        await model.pushToTalkKeyDown(at: pressTime)
        await model.pushToTalkKeyUp(at: pressTime.addingTimeInterval(0.05))
        time.withValue { $0 += captured }
        await model.pushToTalkKeyDown(at: pressTime.addingTimeInterval(0.15))
        await model.pushToTalkKeyUp(at: pressTime.addingTimeInterval(0.2))

        expectNoDifference(log.entries, ["start", "stop", "cancel", "unduck", "hide"])
        expectNoDifference(model.sessionState, .idle)
        expectNoDifference(model.menuTransientMessage, nil)
    }

    @Test(arguments: [0.31, 5])
    func `a recording that ran long enough to hold speech and holds no audio shows that transcription failed`(captured: TimeInterval) async {
        let log = RecordingLog()
        let time = LockIsolated(pressTime)
        let model = makeMeasuredRecordingModel(log: log, recorded: 1) {
            $0.date = DateGenerator { time.value }
            $0.logClient.error = { _, _ in }
            $0.audioClient.stopRecording = {
                log.append("stop")
                throw NoAudio()
            }
        }

        await model.pushToTalkKeyDown(at: pressTime)
        await model.pushToTalkKeyUp(at: pressTime.addingTimeInterval(0.05))
        time.withValue { $0 += captured }
        await model.pushToTalkKeyDown(at: pressTime.addingTimeInterval(0.15))
        await model.pushToTalkKeyUp(at: pressTime.addingTimeInterval(0.2))
        await model.capsuleFollowUpTask?.value

        expectNoDifference(log.entries, ["start", "stop", "cancel", "unduck", "error", "hide"])
        expectNoDifference(model.menuTransientMessage, "Transcription failed")
    }

    @Test
    func `a hands-free recording keeps running on the press and stops on the release`() async {
        let log = RecordingLog()
        let model = makeRecordingModel(log: log)
        await model.pushToTalkKeyDown(at: pressTime)
        await model.pushToTalkKeyUp(at: pressTime.addingTimeInterval(0.1))

        await model.pushToTalkKeyDown(at: pressTime.addingTimeInterval(5))
        expectNoDifference(log.entries, ["start"])
        expectNoDifference(model.sessionState, .recording)
        await model.pushToTalkKeyUp(at: pressTime.addingTimeInterval(5.1))

        expectNoDifference(log.entries, ["start", "stop"])
        expectNoDifference(model.sessionState, .idle)
    }

    @Test
    func `an abandoned press disarms the stop and leaves a hands-free recording running`() async {
        let log = RecordingLog()
        let model = makeRecordingModel(log: log)
        await model.pushToTalkKeyDown(at: pressTime)
        await model.pushToTalkKeyUp(at: pressTime.addingTimeInterval(0.1))

        await model.pushToTalkKeyDown(at: pressTime.addingTimeInterval(5))
        await model.pushToTalkAbandoned()
        await model.pushToTalkKeyUp(at: pressTime.addingTimeInterval(5.1))
        expectNoDifference(log.entries, ["start"])
        expectNoDifference(model.sessionState, .recording)

        await model.pushToTalkKeyDown(at: pressTime.addingTimeInterval(9))
        await model.pushToTalkKeyUp(at: pressTime.addingTimeInterval(9.1))
        expectNoDifference(log.entries, ["start", "stop"])
    }

    @Test
    func `a recording without microphone access points the user at the menu bar icon, but not before setup ends`() async {
        let model = makeModel {
            $0.continuousClock = ImmediateClock()
            $0.permissionsClient.requestMicrophonePermission = { false }
            $0.permissionsClient.microphonePermissionState = { .denied }
        }
        model.$hasCompletedSetup.withLock { $0 = false }
        model.remindAboutMicrophone()
        #expect(model.microphoneReminders == 0)

        model.$hasCompletedSetup.withLock { $0 = true }
        await model.pushToTalkKeyDown(at: pressTime)

        #expect(model.microphoneReminders == 1)
        #expect(MenuBarContentViewModel(appModel: model).needsMicrophonePermission)
    }

    @Test
    func `Petal listens to every key press only while it records`() async {
        let log = RecordingLog()
        let model = makeRecordingModel(log: log) {
            $0.keyboardClient.start = { _ in log.append("listen") }
            $0.keyboardClient.stop = { log.append("stop listening") }
        }

        await model.pushToTalkKeyDown(at: pressTime)
        expectNoDifference(log.entries, ["start", "listen"])
        await model.pushToTalkKeyUp(at: pressTime.addingTimeInterval(3))

        expectNoDifference(log.entries, ["start", "listen", "stop listening", "stop"])
    }

    @Test
    func `a press while the cancel prompt shows dismisses the prompt, and its release stops a hands-free recording`() async throws {
        let log = RecordingLog()
        let prompt = AsyncGate()
        let keys = Mutex<KeyPressHandler?>(nil)
        let model = makeRecordingModel(log: log) {
            $0.keyboardClient.start = { handler in keys.withLock { $0 = handler } }
            $0.floatingCapsuleClient.showCancelConfirmation = { await prompt.wait() }
        }
        await model.pushToTalkKeyDown(at: pressTime)
        let keyPressed = try #require(keys.withLock { $0 })
        await model.pushToTalkKeyUp(at: pressTime.addingTimeInterval(0.1))

        #expect(keyPressed(.escape))
        await model.pushToTalkKeyDown(at: pressTime.addingTimeInterval(5))
        #expect(!keyPressed(.character("y")))
        expectNoDifference(log.entries, ["start"])
        await model.pushToTalkKeyUp(at: pressTime.addingTimeInterval(5.1))

        expectNoDifference(log.entries, ["start", "stop"])
        await prompt.open()
    }

    @Test(arguments: ShortcutActivation.allCases)
    func `the cancel prompt owns the recording in every mode, so a release while it shows keeps the recording running until the next press and release`(activation: ShortcutActivation) async throws {
        let log = RecordingLog()
        let prompt = AsyncGate()
        let keys = Mutex<KeyPressHandler?>(nil)
        let model = makeRecordingModel(log: log) {
            $0.keyboardClient.start = { handler in keys.withLock { $0 = handler } }
            $0.floatingCapsuleClient.showCancelConfirmation = { await prompt.wait() }
        }
        model.$shortcutActivation.withLock { $0 = activation }
        await model.pushToTalkKeyDown(at: pressTime)
        let keyPressed = try #require(keys.withLock { $0 })

        #expect(keyPressed(.escape))
        await model.pushToTalkKeyUp(at: pressTime.addingTimeInterval(3))
        expectNoDifference(model.sessionState, .recording)
        await model.pushToTalkKeyDown(at: pressTime.addingTimeInterval(5))
        await model.pushToTalkAbandoned()
        expectNoDifference(log.entries, ["start"])
        expectNoDifference(model.sessionState, .recording)

        await model.pushToTalkKeyDown(at: pressTime.addingTimeInterval(8))
        await model.pushToTalkKeyUp(at: pressTime.addingTimeInterval(8.1))
        expectNoDifference(log.entries, ["start", "stop"])
        await prompt.open()
    }

    @Test
    func `a release while the cancel prompt shows does not perform the stop that its press armed`() async throws {
        let log = RecordingLog()
        let prompt = AsyncGate()
        let keys = Mutex<KeyPressHandler?>(nil)
        let model = makeRecordingModel(log: log) {
            $0.keyboardClient.start = { handler in keys.withLock { $0 = handler } }
            $0.floatingCapsuleClient.showCancelConfirmation = { await prompt.wait() }
        }
        await model.pushToTalkKeyDown(at: pressTime)
        let keyPressed = try #require(keys.withLock { $0 })
        await model.pushToTalkKeyUp(at: pressTime.addingTimeInterval(0.1))

        await model.pushToTalkKeyDown(at: pressTime.addingTimeInterval(5))
        #expect(keyPressed(.escape))
        await model.pushToTalkKeyUp(at: pressTime.addingTimeInterval(5.1))
        expectNoDifference(log.entries, ["start"])
        expectNoDifference(model.sessionState, .recording)

        await model.pushToTalkKeyDown(at: pressTime.addingTimeInterval(8))
        await model.pushToTalkKeyUp(at: pressTime.addingTimeInterval(8.1))
        expectNoDifference(log.entries, ["start", "stop"])
        await prompt.open()
    }

    @Test(arguments: ShortcutActivation.allCases)
    func `an abandoned press cancels the recording it started in every mode`(activation: ShortcutActivation) async {
        let log = RecordingLog()
        let model = makeRecordingModel(log: log)
        model.$shortcutActivation.withLock { $0 = activation }

        await model.pushToTalkKeyDown(at: pressTime)
        await model.pushToTalkAbandoned()

        expectNoDifference(log.entries, ["start", "cancel"])
        expectNoDifference(model.sessionState, .idle)
    }

    @Test
    func `an abandoned press cancels the recording it started while the start is still in flight`() async {
        let log = RecordingLog()
        let start = AsyncGate()
        let model = makeRecordingModel(log: log) {
            $0.audioClient.startRecording = { _ in
                log.append("start")
                await start.wait()
            }
        }

        let pressing = Task { await model.pushToTalkKeyDown(at: pressTime) }
        await start.waitUntilWaiting()
        await model.pushToTalkAbandoned()
        await start.open()
        await pressing.value

        expectNoDifference(log.entries, ["start", "cancel"])
        expectNoDifference(model.sessionState, .idle)
    }

    @Test
    func `in Hold mode every release stops the recording`() async {
        for heldFor in [0.1, 3.0] {
            let log = RecordingLog()
            let model = makeRecordingModel(log: log)
            model.$shortcutActivation.withLock { $0 = .hold }

            await model.pushToTalkKeyDown(at: pressTime)
            await model.pushToTalkKeyUp(at: pressTime.addingTimeInterval(heldFor))

            expectNoDifference(log.entries, ["start", "stop"])
            expectNoDifference(model.sessionState, .idle)
        }
    }

    @Test
    func `in Toggle mode the first release keeps the recording running however long the hold was`() async {
        for heldFor in [0.1, 3.0] {
            let log = RecordingLog()
            let model = makeRecordingModel(log: log)
            model.$shortcutActivation.withLock { $0 = .toggle }

            await model.pushToTalkKeyDown(at: pressTime)
            await model.pushToTalkKeyUp(at: pressTime.addingTimeInterval(heldFor))
            expectNoDifference(log.entries, ["start"])
            expectNoDifference(model.sessionState, .recording)

            await model.pushToTalkKeyDown(at: pressTime.addingTimeInterval(10))
            await model.pushToTalkKeyUp(at: pressTime.addingTimeInterval(10.1))
            expectNoDifference(log.entries, ["start", "stop"])
            expectNoDifference(model.sessionState, .idle)
        }
    }

    @Test
    func `in the default Hold or Toggle mode the chosen hold duration decides whether a release keeps the recording running`() async {
        for (heldFor, keepsRunning) in [(0.25, true), (0.35, false)] {
            let log = RecordingLog()
            let model = makeRecordingModel(log: log)
            model.$pushToTalkThreshold.withLock { $0 = .brief }

            await model.pushToTalkKeyDown(at: pressTime)
            await model.pushToTalkKeyUp(at: pressTime.addingTimeInterval(heldFor))

            expectNoDifference(log.entries, keepsRunning ? ["start"] : ["start", "stop"])
            expectNoDifference(model.sessionState, keepsRunning ? .recording : .idle)
            await model.handleDeepLink(.stop)
        }
    }

    @Test(arguments: [("hold", 0.1, false), ("toggle", 3.0, true)])
    func `the activation mode stored under shortcut_activation decides what a release does`(stored: String, heldFor: TimeInterval, keepsRunning: Bool) async throws {
        let suite = UUID().uuidString
        let store = try #require(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        store.set(stored, forKey: "shortcut_activation")
        let log = RecordingLog()
        let model = makeRecordingModel(log: log) { $0.defaultAppStorage = store }

        await model.pushToTalkKeyDown(at: pressTime)
        await model.pushToTalkKeyUp(at: pressTime.addingTimeInterval(heldFor))

        expectNoDifference(log.entries, keepsRunning ? ["start"] : ["start", "stop"])
        await model.handleDeepLink(.stop)
    }

    @Test
    func `Settings shows the hold duration only in the default Hold or Toggle mode, the one mode that uses it`() {
        let model = makeModel { _ in }
        let settings = withDependencies(from: model) { SettingsViewModel(appModel: model) }
        #expect(settings.shortcutActivation == .holdOrToggle)

        let shown = ShortcutActivation.allCases.filter { activation in
            settings.$shortcutActivation.withLock { $0 = activation }
            return settings.showsHoldDuration
        }

        #expect(shown == [.holdOrToggle])
    }

    @Test
    func `a recording started by a deep link stops when the shortcut is pressed and released`() async {
        let log = RecordingLog()
        let model = makeDeepLinkRecordingModel(log: log)
        await model.handleDeepLink(.start)
        expectNoDifference(model.sessionState, .recording)

        await model.pushToTalkKeyDown(at: pressTime.addingTimeInterval(5))
        expectNoDifference(log.entries, ["start"])
        await model.pushToTalkKeyUp(at: pressTime.addingTimeInterval(5.1))

        expectNoDifference(log.entries, ["start", "stop", "paste words"])
        expectNoDifference(model.sessionState, .idle)
    }

    @Test
    func `a recording started by a deep link keeps running through an abandoned press and through a release or abandon without a press`() async {
        let log = RecordingLog()
        let model = makeDeepLinkRecordingModel(log: log)
        await model.handleDeepLink(.start)

        await model.pushToTalkKeyUp(at: pressTime.addingTimeInterval(1))
        await model.pushToTalkAbandoned()
        await model.pushToTalkKeyDown(at: pressTime.addingTimeInterval(5))
        await model.pushToTalkAbandoned()
        expectNoDifference(log.entries, ["start"])
        expectNoDifference(model.sessionState, .recording)

        await model.handleDeepLink(.stop)
        expectNoDifference(log.entries, ["start", "stop", "paste words"])
    }

    @Test
    func `shortcut events before setup is complete start nothing and open setup`() async {
        let log = RecordingLog()
        let model = makeRecordingModel(log: log)
        model.$hasCompletedSetup.withLock { $0 = false }

        await model.pushToTalkKeyDown(at: pressTime)
        await model.pushToTalkKeyUp(at: pressTime.addingTimeInterval(3))
        await model.pushToTalkKeyDown(at: pressTime.addingTimeInterval(5))
        await model.pushToTalkAbandoned()

        expectNoDifference(log.entries, [])
        expectNoDifference(model.sessionState, .idle)
        expectNoDifference(model.menuTransientMessage, "Finish setup to record")
        #expect(model.onboardingModel != nil)
    }

    @Test
    func `the shortcut event stream drives presses, releases and abandoned presses`() async {
        let log = RecordingLog()
        let events = AsyncStream<ShortcutEvent>.makeStream()
        let model = makeRecordingModel(log: log) {
            $0.shortcutClient.events = { events.stream }
        }
        model.listenForShortcutEvents()

        events.continuation.yield(.pressed(.dictate, at: pressTime))
        await waitUntil { model.sessionState == .recording }
        events.continuation.yield(.released(.dictate, at: pressTime.addingTimeInterval(3)))
        await waitUntil { model.isIdle }
        events.continuation.yield(.pressed(.dictate, at: pressTime.addingTimeInterval(10)))
        await waitUntil { model.sessionState == .recording }
        events.continuation.yield(.abandoned(.dictate))
        await waitUntil { model.isIdle }
        events.continuation.finish()

        expectNoDifference(log.entries, ["start", "stop", "start", "cancel"])
    }

    @Test
    func `the stored shortcut is served with the Accessibility state, and nothing is served while it is off`() async {
        let served = Mutex<[Served]>([])
        let model = makeModel {
            $0.shortcutClient.serve = { triggers, granted in served.withLock { $0.append(Served(triggers, granted)) } }
            $0.permissionsClient.hasAccessibilityPermission = { true }
        }
        let fnTwice = ShortcutTrigger.doubleTap(.function)
        model.$pushToTalkShortcut.withLock { $0 = .on(fnTwice) }

        model.serveShortcuts()
        await model.refreshPermissionStatusAsync()
        model.$pushToTalkShortcut.withLock { $0 = .off }
        model.serveShortcuts()

        expectNoDifference(served.withLock { $0 }, [
            Served([.dictate: fnTwice], false),
            Served([.dictate: fnTwice], true),
            Served([:], true),
        ])
    }

    @Test
    func `a stored trigger that dictation refuses, such as a bare letter written by hand, is not served`() {
        let served = Mutex<[[ShortcutAction: ShortcutTrigger]]>([])
        let model = makeModel {
            $0.shortcutClient.serve = { triggers, _ in served.withLock { $0.append(triggers) } }
        }
        model.$pushToTalkShortcut.withLock { $0 = ShortcutSetting(rawValue: #"{"kind":"chord","key":0}"#)! }

        model.serveShortcuts()

        expectNoDifference(served.withLock { $0 }, [[:]])
    }

    @Test
    func `nothing is served and the paste hot key is off while a recorder captures`() {
        let log = ServeLog()
        let model = makeModel(log.record)
        model.$pushToTalkShortcut.withLock { $0 = .on(fnAlone) }

        let suspension = model.suspendShortcuts()
        model.serveShortcuts()
        suspension.end()
        suspension.end()

        expectNoDifference(log.entries, [.pasteHotKey(false), .served([:]), .served([:]), .served([.dictate: fnAlone]), .pasteHotKey(true)])
    }

    @Test
    func `at the end of a pause dictation takes back its hot key before a paste shortcut stored on the same keys can`() {
        let log = ServeLog()
        let model = makeModel {
            log.record(&$0)
            $0.pasteShortcut.current = { KeyboardShortcuts.Shortcut(.space, modifiers: .option) }
        }
        model.$pushToTalkShortcut.withLock { $0 = .on(optionSpace) }

        model.suspendShortcuts().end()

        expectNoDifference(log.entries.suffix(2), [.served([.dictate: optionSpace]), .pasteHotKey(true)])
    }

    @Test
    func `a capture that goes away without ending still lets shortcuts be served again`() {
        let log = ServeLog()
        let model = makeModel(log.record)
        model.$pushToTalkShortcut.withLock { $0 = .on(fnAlone) }

        do { _ = model.suspendShortcuts() }

        expectNoDifference(log.entries, [.pasteHotKey(false), .served([:]), .served([.dictate: fnAlone]), .pasteHotKey(true)])
    }

    @Test
    func `shortcuts stay paused until every recorder has stopped capturing`() {
        let log = ServeLog()
        let model = makeModel(log.record)
        model.$pushToTalkShortcut.withLock { $0 = .on(fnAlone) }

        let settings = model.suspendShortcuts()
        let onboarding = model.suspendShortcuts()
        settings.end()
        onboarding.end()

        expectNoDifference(log.entries, [
            .pasteHotKey(false), .served([:]), .served([:]), .served([:]), .served([.dictate: fnAlone]), .pasteHotKey(true),
        ])
    }

    @Test
    func `the stored shortcut is served again on every permission poll`() async {
        let clock = TestClock()
        let served = Mutex(0)
        let model = makeModel {
            $0.continuousClock = clock
            $0.shortcutClient.serve = { _, _ in served.withLock { $0 += 1 } }
        }

        model.startPermissionMonitoring()
        await waitUntil { served.withLock { $0 } > 0 }
        let afterFirstPoll = served.withLock { $0 }
        await clock.advance(by: .seconds(10))
        await waitUntil { served.withLock { $0 } == afterFirstPoll + 1 }
        await clock.advance(by: .seconds(10))
        await waitUntil { served.withLock { $0 } == afterFirstPoll + 2 }
    }

    @Test
    func `a permission poll while a recorder captures serves no shortcut`() async {
        let clock = TestClock()
        let log = ServeLog()
        let model = makeModel {
            log.record(&$0)
            $0.continuousClock = clock
        }
        model.$pushToTalkShortcut.withLock { $0 = .on(fnAlone) }
        let suspension = model.suspendShortcuts()

        model.startPermissionMonitoring()
        await waitUntil { log.entries.count >= 3 }
        let afterFirstPoll = log.entries.count
        await clock.advance(by: .seconds(10))
        await waitUntil { log.entries.count > afterFirstPoll }

        #expect(log.entries.dropFirst().allSatisfy { $0 == .served([:]) })
        suspension.end()
        #expect(log.entries.suffix(2) == [.served([.dictate: fnAlone]), .pasteHotKey(true)])
    }

    @Test
    func `a shortcut recorded in Settings or Onboarding is stored and served at once`() {
        let log = ServeLog()
        let model = makeModel(log.record)
        let settings = withDependencies(from: model) { SettingsViewModel(appModel: model) }
        model.beginOnboardingFlow()
        let onboarding = model.onboardingModel!

        settings.shortcut = .on(fnAlone)
        #expect(onboarding.shortcut == .on(fnAlone))
        #expect(model.pushToTalkShortcut == .on(fnAlone))

        onboarding.shortcut = .on(.doubleTap(.function))
        #expect(settings.shortcut == .on(.doubleTap(.function)))

        settings.shortcut = .off

        expectNoDifference(log.entries, [.served([.dictate: fnAlone]), .served([.dictate: .doubleTap(.function)]), .served([:])])
    }

    @Test
    func `the recorders of Settings and Onboarding pause the shortcuts while they capture`() {
        let log = ServeLog()
        let model = makeModel(log.record)
        model.$pushToTalkShortcut.withLock { $0 = .on(fnAlone) }
        let settings = withDependencies(from: model) { SettingsViewModel(appModel: model) }
        model.beginOnboardingFlow()

        settings.suspendShortcuts().end()
        model.onboardingModel?.suspendShortcuts?()?.end()

        let pause: [ShortcutStep] = [.pasteHotKey(false), .served([:]), .served([.dictate: fnAlone]), .pasteHotKey(true)]
        expectNoDifference(log.entries, pause + pause)
    }

    @Test
    func `a dictation shortcut recorded in Settings or Onboarding is served only after the paste shortcut on its keys is cleared`() {
        let log = ServeLog()
        let model = makeModel {
            log.record(&$0)
            $0.pasteShortcut.current = { KeyboardShortcuts.Shortcut(.space, modifiers: .option) }
        }
        let settings = withDependencies(from: model) { SettingsViewModel(appModel: model) }
        model.beginOnboardingFlow()
        let rightOptionSpace = ShortcutTrigger.chord(KeyChord(modifiers: ModifierSet(option: .right), key: space))

        settings.shortcut = .on(fnAlone)
        #expect(!log.entries.contains(.pasteRevoked))

        settings.shortcut = .on(rightOptionSpace)
        model.onboardingModel?.shortcut = .on(optionSpace)

        #expect(log.entries.suffix(4) == [.pasteRevoked, .served([.dictate: rightOptionSpace]), .pasteRevoked, .served([.dictate: optionSpace])])
    }

    @Test
    func `a paste shortcut recorded on the keys of the dictation hot key is cleared, and then dictation is served`() {
        let log = ServeLog()
        let paste = Mutex<KeyboardShortcuts.Shortcut?>(nil)
        let model = makeModel {
            log.record(&$0)
            $0.pasteShortcut.current = { paste.withLock { $0 } }
        }
        model.$pushToTalkShortcut.withLock { $0 = .on(optionSpace) }
        let settings = withDependencies(from: model) { SettingsViewModel(appModel: model) }

        paste.withLock { $0 = KeyboardShortcuts.Shortcut(.space, modifiers: .command) }
        settings.pasteLastTranscriptionShortcutRecorded()
        paste.withLock { $0 = KeyboardShortcuts.Shortcut(.space, modifiers: .option) }
        settings.pasteLastTranscriptionShortcutRecorded()

        expectNoDifference(log.entries, [.served([.dictate: optionSpace]), .pasteRevoked, .served([.dictate: optionSpace])])
    }

    @Test
    func `Settings says that a shortcut needs Accessibility only when the event tap must serve it and cannot`() {
        let model = makeModel { _ in }
        let settings = withDependencies(from: model) { SettingsViewModel(appModel: model) }

        settings.shortcut = .off
        #expect(!settings.shortcutNeedsAccessibility)
        settings.shortcut = .on(optionSpace)
        #expect(!settings.shortcutNeedsAccessibility)
        settings.shortcut = .on(fnAlone)
        #expect(settings.shortcutNeedsAccessibility)

        model.accessibilityAuthorized = true
        #expect(!settings.shortcutNeedsAccessibility)
    }

    @Test
    func `Onboarding goes on only with a shortcut that dictation accepts`() {
        let model = makeModel { _ in }
        model.beginOnboardingFlow()
        let onboarding = model.onboardingModel!
        onboarding.currentPage = .shortcut

        onboarding.shortcut = .off
        #expect(onboarding.primaryDisabled)
        onboarding.shortcut = ShortcutSetting(rawValue: #"{"kind":"chord","key":0}"#)!
        #expect(onboarding.primaryDisabled)
        onboarding.shortcut = .on(fnAlone)
        #expect(!onboarding.primaryDisabled)
    }

    private func waitUntil(_ condition: () -> Bool) async {
        while !condition(), !Task.isCancelled { await Task.yield() }
    }

    private func makeRecordingModel(
        log: RecordingLog,
        _ configure: (inout DependencyValues) -> Void = { _ in }
    ) -> AppModel {
        makeModel {
            $0.continuousClock = ImmediateClock()
            $0.audioClient.startRecording = { _ in log.append("start") }
            $0.audioClient.isRecording = { true }
            $0.audioClient.stopRecording = {
                log.append("stop")
                return FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            }
            $0.audioClient.cancelRecording = { log.append("cancel") }
            $0.systemContextClient.focusedApp = { nil }
            $0.transcriptionClient.audioDurationSeconds = { _ in 1 }
            $0.transcriptionClient.transcribe = { _, _, _ in "" }
            $0.historyClient.save = { _, _, _ in false }
            configure(&$0)
        }
    }

    private func makeMeasuredRecordingModel(
        log: RecordingLog,
        recorded: TimeInterval,
        _ configure: (inout DependencyValues) -> Void = { _ in }
    ) -> AppModel {
        makeRecordingModel(log: log) {
            $0.transcriptionClient.audioDurationSeconds = { _ in recorded }
            $0.transcriptionClient.transcribe = { _, _, _ in
                log.append("transcribe")
                return ""
            }
            $0.historyClient.save = { _, _, _ in
                log.append("history")
                return false
            }
            $0.playbackDuckingClient.stopDucking = { log.append("unduck") }
            $0.floatingCapsuleClient.showError = { _ in log.append("error") }
            $0.floatingCapsuleClient.hide = { log.append("hide") }
            configure(&$0)
        }
    }

    private func makeDeepLinkRecordingModel(log: RecordingLog) -> AppModel {
        makeRecordingModel(log: log) {
            $0.continuousClock = TestClock()
            $0.transcriptionClient.prepareModelIfNeeded = { _ in }
            $0.transcriptionClient.transcribe = { _, _, _ in "words" }
            $0.pasteClient.paste = { text, _ in
                log.append("paste \(text)")
                return .pasted
            }
        }
    }

    @Test
    func `a microphone that stops during a recording ends it and transcribes the captured speech`() async {
        let transcribed = Mutex(0)
        let model = makeModel {
            $0.continuousClock = ImmediateClock()
            $0.logClient.error = { _, _ in }
            $0.audioClient.isRecording = { true }
            $0.audioClient.stopRecording = { FileManager.default.temporaryDirectory.appending(path: UUID().uuidString) }
            $0.systemContextClient.focusedApp = { nil }
            $0.transcriptionClient.audioDurationSeconds = { _ in 1 }
            $0.transcriptionClient.transcribe = { _, _, _ in
                transcribed.withLock { $0 += 1 }
                return ""
            }
            $0.historyClient.save = { _, _, _ in false }
        }
        await model.pushToTalkKeyDown(at: pressTime)
        await model.pushToTalkKeyUp(at: pressTime.addingTimeInterval(0.1))
        expectNoDifference(model.sessionState, .recording)

        await model.audioInputInterrupted()

        #expect(transcribed.withLock { $0 } == 1)
        expectNoDifference(model.sessionState, .idle)
    }

    private func makeModel(_ configure: (inout DependencyValues) -> Void) -> AppModel {
        withDependencies {
            $0.uuid = .incrementing
            $0.date.now = Date(timeIntervalSince1970: 0)
            $0.logClient.debug = { _, _ in }
            $0.soundClient.play = { _ in }
            $0.downloadClient.modelDirectoryURL = { _ in FileManager.default.temporaryDirectory }
            configure(&$0)
        } operation: {
            let model = AppModel()
            model.$hasCompletedSetup.withLock { $0 = true }
            return model
        }
    }
}

private let pressTime = Date(timeIntervalSince1970: 0)

private struct NoAudio: Error {}
private let fnAlone = ShortcutTrigger.chord(SingleKey.function.chord)
private let space = KeyCode(rawValue: UInt16(kVK_Space))!
private let optionSpace = ShortcutTrigger.chord(KeyChord(modifiers: ModifierSet(option: .either), key: space))

private enum ShortcutStep: Equatable, Sendable {
    case served([ShortcutAction: ShortcutTrigger])
    case pasteHotKey(Bool)
    case pasteRevoked
}

private struct Served: Equatable, Sendable {
    var triggers: [ShortcutAction: ShortcutTrigger]
    var accessibilityGranted: Bool

    init(_ triggers: [ShortcutAction: ShortcutTrigger], _ accessibilityGranted: Bool) {
        self.triggers = triggers
        self.accessibilityGranted = accessibilityGranted
    }
}

private typealias RecordingLog = Log<String>
private typealias ServeLog = Log<ShortcutStep>

private extension Log<ShortcutStep> {
    func record(_ dependencies: inout DependencyValues) {
        dependencies.shortcutClient.serve = { triggers, _ in self.append(.served(triggers)) }
        dependencies.pasteShortcut.setEnabled = { self.append(.pasteHotKey($0)) }
        dependencies.pasteShortcut.revokeAndBeep = { self.append(.pasteRevoked) }
    }
}

private final class Log<Entry: Sendable>: Sendable {
    private let storage = Mutex<[Entry]>([])

    var entries: [Entry] { storage.withLock { $0 } }

    func append(_ entry: Entry) {
        storage.withLock { $0.append(entry) }
    }
}
