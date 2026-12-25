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
    private var activeRecording: (any AudioRecording)?
    private var standby: (configuration: AudioCaptureConfiguration, recording: any AudioRecording)?
    private var standbyStreams = false
    private var captureFallbackInputUID: String?
    private var inputChangeObservers: [any NSObjectProtocol] = []
    private var inputChangeListener: AudioObjectPropertyListenerBlock?
    private var levelHandler: LevelHandler = { _ in }
    private let interruption = Mutex<AsyncStream<Void>.Continuation?>(nil)

    init(audioFixtureURL: @escaping @Sendable () -> URL? = FixtureRecording.requestedURL) {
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
                continuation.resume(returning: activeRecording?.isRecording == true)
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

    func startRecording(levelHandler: @escaping LevelHandler) async throws {
        _ = try await start(streaming: false, levelHandler: levelHandler)
    }

    func startStreamingRecording(levelHandler: @escaping LevelHandler) async throws -> AudioSampleStream {
        guard let stream = try await start(streaming: true, levelHandler: levelHandler) else {
            throw AudioClientError.failedToStart
        }
        return stream
    }

    private func start(streaming: Bool, levelHandler: @escaping LevelHandler) async throws -> AudioSampleStream? {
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
        guard activeRecording == nil, audioFixtureURL() == nil else { return }
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { return }
        observeInputChangesLocked()
        let configuration = AudioCaptureConfiguration.current(streaming: standbyStreams)
        if standbyMatches(configuration) { return }
        discardStandbyLocked()

        do {
            let needsCaptureFallback = configuration.usesSystemDefault
                && configuration.defaultInputUID != nil && captureFallbackInputUID == configuration.defaultInputUID
            let device = configuration.captureDevice(needsCaptureFallback: needsCaptureFallback)
            standby = (configuration, try makeRecording(device: device, streaming: configuration.streaming))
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
        levelHandler: @escaping LevelHandler,
        sampleProducer: AudioSampleProducer?
    ) throws {
        guard activeRecording == nil else { throw AudioClientError.failedToStart }
        self.levelHandler = levelHandler

        if let fixtureURL = audioFixtureURL() {
            return try activate(FixtureRecording(url: fixtureURL, queue: stateQueue), sampleProducer: sampleProducer)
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
            let recording = try prepared ?? makeRecording(device: device, streaming: standbyStreams)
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
            try activate(makeRecording(device: fallback, streaming: false), sampleProducer: nil)
            captureFallbackInputUID = configuration.defaultInputUID
        }
    }

    private func makeRecording(device: AVCaptureDevice?, streaming: Bool) throws -> any AudioRecording {
        let url = RecordingFiles.newURL(
            extension: device == nil ? DefaultInputAudioRecording.fileExtension : SelectedInputAudioRecording.fileExtension
        )
        do {
            if let device {
                return try SelectedInputAudioRecording(device: device, url: url, streaming: streaming)
            }
            guard !streaming else { throw AudioClientError.failedToStart }
            return try DefaultInputAudioRecording(url: url, queue: stateQueue)
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }

    private func activate(_ recording: any AudioRecording, sampleProducer: AudioSampleProducer?) throws {
        do {
            try recording.start(levelHandler: levelHandler, sampleProducer: sampleProducer) { [weak self] in
                self?.interruption.withLock { _ = $0?.yield() }
            }
            activeRecording = recording
        } catch {
            recording.discard()
            throw error
        }
    }

    func unfinishedRecordings() async -> [URL] {
        await withCheckedContinuation { continuation in
            stateQueue.async { [self] in
                let active = Set([standby?.recording.url, activeRecording?.url].compactMap { $0?.standardizedFileURL })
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
        guard let activeRecording else { throw AudioClientError.notRecording }
        defer { finishRecordingLocked() }
        return try activeRecording.stop()
    }

    private func finishRecordingLocked() {
        activeRecording = nil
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
        guard let activeRecording else { return }
        activeRecording.discard()
        finishRecordingLocked()
    }

    private func scheduleWarmup() {
        stateQueue.async { [weak self] in
            self?.warmupStandbyLocked()
        }
    }

    private static let inputChangeAddresses = [
        AudioHardware.address(kAudioHardwarePropertyDefaultInputDevice),
        AudioHardware.address(kAudioHardwarePropertyDevices),
    ]
}
