@preconcurrency import AVFoundation
import CoreAudio
import Foundation
import OSLog
import Shared
import Synchronization

let audioCaptureLogger = Logger(subsystem: "com.optimalapps.petal", category: "AudioClient")

// Capture state is confined to stateQueue.
final class LiveAudioCaptureRuntime: @unchecked Sendable {
    static let shared = LiveAudioCaptureRuntime()

    private let stateQueue = DispatchQueue(label: "com.petal.audio.capture.runtime", qos: .userInitiated)
    private let audioFixtureURL: @Sendable () -> URL?
    private var activeRecording: HardwareRecording?
    private var standby: (configuration: AudioCaptureConfiguration, recording: HardwareRecording)?
    private var standbyStreams = false
    private var captureFallbackInputUID: String?
    private var inputChangeObservers: [any NSObjectProtocol] = []
    private var inputChangeListener: AudioObjectPropertyListenerBlock?
    private var simulatedRecordingSourceURL: URL?
    private var simulatedSamples: [Float] = []
    private var simulatedSampleOffset = 0
    private var simulatedProducer: AudioSampleProducer?
    private var levelHandler: @Sendable (Double) -> Void = { _ in }
    private var levelTimer: DispatchSourceTimer?
    private var levelProcessor = LevelProcessor()
    private let interruption = Mutex<AsyncStream<Void>.Continuation?>(nil)

    init(audioFixtureURL: @escaping @Sendable () -> URL? = LiveAudioCaptureRuntime.e2eAudioFixtureURL) {
        self.audioFixtureURL = audioFixtureURL
    }

    deinit {
        for observer in inputChangeObservers { NotificationCenter.default.removeObserver(observer) }
        if let inputChangeListener {
            for var address in Self.inputChangeAddresses {
                AudioObjectRemovePropertyListenerBlock(AudioHardware.system, &address, stateQueue, inputChangeListener)
            }
        }
    }

    func isRecording() async -> Bool {
        await withCheckedContinuation { continuation in
            stateQueue.async { [self] in
                continuation.resume(returning: simulatedRecordingSourceURL != nil
                    || activeRecording?.isRecording == true)
            }
        }
    }

    func interruptions() -> AsyncStream<Void> {
        let (stream, continuation) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        interruption.withLock {
            $0?.finish()
            $0 = continuation
        }
        return stream
    }

    func warmup(streaming: Bool) {
        stateQueue.async { [self] in
            standbyStreams = streaming
            warmupStandbyLocked()
        }
    }

    func startRecording(levelHandler: @escaping @Sendable (Double) -> Void) async throws {
        _ = try await start(streaming: false, levelHandler: levelHandler)
    }

    func startStreamingRecording(levelHandler: @escaping @Sendable (Double) -> Void) async throws -> AudioSampleStream {
        guard let stream = try await start(streaming: true, levelHandler: levelHandler) else {
            throw AudioClientError.failedToStart
        }
        return stream
    }

    private func start(streaming: Bool, levelHandler: @escaping @Sendable (Double) -> Void) async throws -> AudioSampleStream? {
        try await withCheckedThrowingContinuation { continuation in
            stateQueue.async { [self] in
                continuation.resume(with: Result {
                    try AudioRecordingStartup.start(streaming: streaming) { producer in
                        try startRecordingLocked(levelHandler: levelHandler, sampleProducer: producer)
                    }
                })
            }
        }
    }

    private func warmupStandbyLocked() {
        guard activeRecording == nil, simulatedRecordingSourceURL == nil else { return }
        guard audioFixtureURL() == nil else { return }
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { return }
        observeInputChangesLocked()
        let streaming = standbyStreams
        let configuration = AudioCaptureConfiguration.current(streaming: streaming)
        if standbyMatches(configuration) { return }
        discardStandbyLocked()

        do {
            let needsCaptureFallback = configuration.usesSystemDefault
                && configuration.defaultInputUID != nil && captureFallbackInputUID == configuration.defaultInputUID
            let device = configuration.captureDevice(needsCaptureFallback: needsCaptureFallback)
            standby = (configuration, try HardwareRecording(device: device, streaming: streaming))
        } catch {
            audioCaptureLogger.debug("Audio preparation failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func observeInputChangesLocked() {
        guard inputChangeObservers.isEmpty else { return }
        let rewarm: @Sendable () -> Void = { [weak self] in self?.scheduleWarmup() }
        inputChangeObservers = [AVCaptureDevice.wasConnectedNotification, AVCaptureDevice.wasDisconnectedNotification].map {
            NotificationCenter.default.addObserver(forName: $0, object: nil, queue: nil) { _ in rewarm() }
        }
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.warmupStandbyLocked() }
        for var address in Self.inputChangeAddresses {
            AudioObjectAddPropertyListenerBlock(AudioHardware.system, &address, stateQueue, listener)
        }
        inputChangeListener = listener
    }

    private func standbyMatches(_ configuration: AudioCaptureConfiguration) -> Bool {
        guard let standby else { return false }
        let device = standby.recording.captureDevice
        return standby.configuration.canReuse(
            for: configuration, captureDeviceID: device?.uniqueID, captureDeviceIsConnected: device?.isConnected ?? true
        )
    }

    private func discardStandbyLocked() {
        standby?.recording.discard()
        standby = nil
    }

    private func startRecordingLocked(
        levelHandler: @escaping @Sendable (Double) -> Void,
        sampleProducer: AudioSampleProducer? = nil
    ) throws {
        guard activeRecording == nil, simulatedRecordingSourceURL == nil else {
            throw AudioClientError.failedToStart
        }
        self.levelHandler = levelHandler

        if let e2eAudioURL = audioFixtureURL() {
            if let sampleProducer {
                simulatedSamples = try AudioSampleProducer.readFixture(e2eAudioURL)
                simulatedSampleOffset = 0
                simulatedProducer = sampleProducer
            }
            simulatedRecordingSourceURL = e2eAudioURL
            startLevelPollingLocked()
            return
        }

        standbyStreams = sampleProducer != nil
        let configuration = AudioCaptureConfiguration.current(streaming: standbyStreams)
        if !standbyMatches(configuration) { discardStandbyLocked() }
        let prepared = standby?.recording
        standby = nil
        let device = prepared?.captureDevice ?? configuration.captureDevice(needsCaptureFallback: false)
        if let resolvedUID = configuration.resolvedCaptureUID,
           let resolvedName = device?.localizedName,
           device?.uniqueID == resolvedUID
        {
            audioCaptureLogger.debug("Avoiding Bluetooth default input; using \(resolvedName, privacy: .public)")
        }
        do {
            let recording = try prepared ?? HardwareRecording(device: device, streaming: standbyStreams)
            try activate(recording, sampleProducer: sampleProducer)
        } catch {
            if prepared?.captureDevice != nil {
                audioCaptureLogger.warning("Prepared capture failed; retrying a fresh session: \(error.localizedDescription, privacy: .public)")
                throw PreparedCaptureStartFailure.unavailable
            }
            // CoreAudio's default recorder can retain a disconnected USB or Bluetooth microphone.
            guard device == nil, !standbyStreams,
                  let fallback = configuration.fallbackCaptureDevice()
            else { throw error }
            try activate(HardwareRecording(device: fallback, streaming: false), sampleProducer: nil)
            captureFallbackInputUID = configuration.defaultInputUID
        }
    }

    private func activate(_ recording: HardwareRecording, sampleProducer: AudioSampleProducer?) throws {
        do {
            switch recording {
            case .capture(let capture):
                try capture.start(levelHandler: levelHandler, sampleProducer: sampleProducer) { [weak self] in
                    self?.interruption.withLock { _ = $0?.yield() }
                }
            case .recorder(let recorder):
                guard recorder.record() else { throw AudioClientError.failedToStart }
            }
            activeRecording = recording
            if case .recorder = recording { startLevelPollingLocked() }
        } catch {
            recording.discard()
            throw error
        }
    }

    func unfinishedRecordings() async -> [URL] {
        await withCheckedContinuation { continuation in
            stateQueue.async { [self] in
                let active = Set([standby?.recording.url, activeRecording?.url, simulatedRecordingSourceURL].compactMap { $0?.standardizedFileURL })
                continuation.resume(returning: RecordingFiles.unfinished(excluding: active))
            }
        }
    }

    func activeInputKind() async -> AudioInputKind {
        await withCheckedContinuation { continuation in
            stateQueue.async { [self] in
                let device = activeRecording?.captureDevice.map { AudioHardware.device(uid: $0.uniqueID) }
                    ?? AudioInputRouting.defaultInputDevice
                continuation.resume(returning: device.flatMap(AudioInputRouting.inputKind(of:)) ?? .other)
            }
        }
    }

    func stopRecording() async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            stateQueue.async { [self] in
                continuation.resume(with: Result { try stopRecordingLocked() })
            }
        }
    }

    private func stopRecordingLocked() throws -> URL {
        if let fixtureURL = simulatedRecordingSourceURL {
            return try stopSimulatedRecordingLocked(sourceURL: fixtureURL)
        }

        guard let activeRecording else { throw AudioClientError.notRecording }
        defer { finishHardwareRecording() }
        switch activeRecording {
        case .capture(let capture):
            return try capture.stop()
        case .recorder(let recorder):
            recorder.stop()
            return try RecordingFiles.finishedWAV(at: recorder.url)
        }
    }

    private func finishHardwareRecording() {
        activeRecording = nil
        stopLevelPollingLocked()
        levelHandler(0)
        scheduleWarmup()
    }

    func cancelRecording() async {
        await withCheckedContinuation { continuation in
            stateQueue.async { [self] in
                cancelRecordingLocked()
                continuation.resume()
            }
        }
    }

    private func cancelRecordingLocked() {
        if simulatedRecordingSourceURL != nil {
            simulatedProducer?.finish(throwing: CancellationError())
            simulatedProducer = nil
            simulatedSamples.removeAll()
            stopLevelPollingLocked()
            simulatedRecordingSourceURL = nil
            levelHandler(0)
            return
        }

        guard let activeRecording else { return }
        activeRecording.discard()
        finishHardwareRecording()
    }

    private func scheduleWarmup() {
        stateQueue.async { [weak self] in
            self?.warmupStandbyLocked()
        }
    }

    private func stopSimulatedRecordingLocked(sourceURL: URL) throws -> URL {
        stopLevelPollingLocked()
        // An unattended recording consumes the whole fixture, even when stopped immediately.
        simulatedProducer?.append(Array(simulatedSamples.dropFirst(simulatedSampleOffset)))
        simulatedProducer?.finish()
        simulatedProducer = nil
        simulatedSamples.removeAll()
        simulatedRecordingSourceURL = nil
        levelHandler(0)

        let outputURL = FileManager.default.temporaryDirectory
            .appending(path: "petal-e2e-\(UUID().uuidString).wav")
        try FileManager.default.copyItem(at: sourceURL, to: outputURL)
        return try RecordingFiles.finishedWAV(at: outputURL)
    }

    private static let meterIntervalMilliseconds = 60

    private func startLevelPollingLocked() {
        levelTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: stateQueue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(Self.meterIntervalMilliseconds))
        timer.setEventHandler { [weak self] in self?.pollLevelLocked() }
        levelTimer = timer
        timer.resume()
    }

    private func pollLevelLocked() {
        let level: Double
        if simulatedRecordingSourceURL != nil {
            if let simulatedProducer, simulatedSampleOffset < simulatedSamples.count {
                let end = min(simulatedSampleOffset + speechSampleRate * Self.meterIntervalMilliseconds / 1_000, simulatedSamples.count)
                simulatedProducer.append(Array(simulatedSamples[simulatedSampleOffset..<end]))
                simulatedSampleOffset = end
            }
            level = 0.34
        } else if case let .recorder(recorder) = activeRecording, recorder.isRecording {
            recorder.updateMeters()
            level = LevelProcessor.normalizePower(recorder.averagePower(forChannel: 0))
        } else {
            return
        }
        let smoothed = levelProcessor.process(level)
        let handler = levelHandler
        DispatchQueue.main.async { handler(smoothed) }
    }

    private func stopLevelPollingLocked() {
        levelTimer?.cancel()
        levelTimer = nil
    }

    nonisolated private static func e2eAudioFixtureURL() -> URL? {
        let environment = ProcessInfo.processInfo.environment
        if let path = environment["PETAL_E2E_AUDIO_FILE"], !path.isEmpty {
            let url = URL(fileURLWithPath: path)
            if FileManager.default.fileExists(atPath: url.path) {
                return url
            }
        }

        if let path = UserDefaults.standard.string(forKey: "e2e_audio_file"), !path.isEmpty {
            let url = URL(fileURLWithPath: path)
            if FileManager.default.fileExists(atPath: url.path) {
                return url
            }
        }

        return nil
    }

    private static let inputChangeAddresses = [
        AudioHardware.address(kAudioHardwarePropertyDefaultInputDevice),
        AudioHardware.address(kAudioHardwarePropertyDevices),
    ]
}
