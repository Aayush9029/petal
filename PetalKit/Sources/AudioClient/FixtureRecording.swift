import AVFoundation
import Foundation
import Shared

/// Plays an audio file in place of a microphone, for unattended runs.
final class FixtureRecording: AudioRecording {
    let url: URL
    private let queue: DispatchQueue
    private var producer: AudioSampleProducer?
    private var remainingSamples: ArraySlice<Float> = []
    private var levelPoll: LevelPoll?

    /// The end-to-end scripts name the file in the environment or in the defaults.
    static func requestedURL() -> URL? {
        [ProcessInfo.processInfo.environment["PETAL_E2E_AUDIO_FILE"], UserDefaults.standard.string(forKey: "e2e_audio_file")]
            .compactMap(\.self)
            .first(where: FileManager.default.fileExists(atPath:))
            .map(URL.init(fileURLWithPath:))
    }

    init(url: URL, queue: DispatchQueue) {
        self.url = url
        self.queue = queue
    }

    func start(levelHandler: @escaping LevelHandler, sampleProducer: AudioSampleProducer?, onInterruption _: @escaping @Sendable () -> Void) throws {
        if let sampleProducer {
            remainingSamples = try Self.samples(of: url)[...]
            producer = sampleProducer
        }
        levelPoll = LevelPoll(on: queue, levelHandler: levelHandler) { [weak self] in
            self?.produceSamples(speechSampleRate * LevelPoll.intervalMilliseconds / 1_000)
            return 0.34
        }
    }

    func stop() throws -> URL {
        levelPoll = nil
        // An unattended recording consumes the whole fixture, even when stopped immediately.
        produceSamples(remainingSamples.count)
        producer?.finish()

        let outputURL = FileManager.default.temporaryDirectory
            .appending(path: "petal-e2e-\(UUID().uuidString).wav")
        try FileManager.default.copyItem(at: url, to: outputURL)
        return try RecordingFiles.finished(at: outputURL)
    }

    func discard() {
        levelPoll = nil
        producer?.finish(throwing: CancellationError())
    }

    private func produceSamples(_ count: Int) {
        guard let producer, !remainingSamples.isEmpty else { return }
        producer.append(Array(remainingSamples.prefix(count)))
        remainingSamples = remainingSamples.dropFirst(count)
    }

    static func samples(of url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        guard file.length > 0, file.length < AVAudioFramePosition(UInt32.max),
              let input = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)),
              let format = AVAudioFormat(standardFormatWithSampleRate: Double(speechSampleRate), channels: 1),
              let converter = AVAudioConverter(from: file.processingFormat, to: format),
              let output = AVAudioPCMBuffer(
                pcmFormat: format,
                frameCapacity: AVAudioFrameCount(ceil(Double(file.length) * Double(speechSampleRate) / file.processingFormat.sampleRate)) + 1024
              )
        else { throw AudioClientError.invalidStreamFormat }
        try file.read(into: input)
        // The input block runs synchronously inside convert. A captured Mutex crashes the Swift 6.4 compiler.
        nonisolated(unsafe) var pendingInput: AVAudioPCMBuffer? = input
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, inputStatus in
            let buffer = pendingInput
            pendingInput = nil
            inputStatus.pointee = buffer == nil ? .endOfStream : .haveData
            return buffer
        }
        if let error { throw error }
        guard status != .error, let samples = output.floatChannelData?[0] else {
            throw AudioClientError.invalidStreamFormat
        }
        return Array(UnsafeBufferPointer(start: samples, count: Int(output.frameLength)))
    }
}
