@preconcurrency import AVFoundation
import Foundation

final class DefaultInputAudioRecording: AudioRecording {
    static let fileExtension = "wav"

    let url: URL
    private let recorder: AVAudioRecorder
    private let queue: DispatchQueue
    private var levelPoll: LevelPoll?

    var isRecording: Bool { recorder.isRecording }

    init(url: URL, queue: DispatchQueue) throws {
        self.url = url
        self.queue = queue
        recorder = try AVAudioRecorder(url: url, settings: Self.settings)
        recorder.isMeteringEnabled = true
        guard recorder.prepareToRecord() else { throw AudioClientError.failedToStart }
    }

    func start(levelHandler: @escaping LevelHandler, sampleProducer _: AudioSampleProducer?, onInterruption _: @escaping @Sendable () -> Void) throws {
        guard recorder.record() else { throw AudioClientError.failedToStart }
        levelPoll = LevelPoll(on: queue, levelHandler: levelHandler) { [recorder] in
            guard recorder.isRecording else { return nil }
            recorder.updateMeters()
            return LevelProcessor.normalizePower(recorder.averagePower(forChannel: 0))
        }
    }

    func stop() throws -> URL {
        levelPoll = nil
        recorder.stop()
        return try RecordingFiles.finished(at: url)
    }

    func discard() {
        levelPoll = nil
        recorder.stop()
        try? FileManager.default.removeItem(at: url)
    }

    private nonisolated(unsafe) static let settings: [String: Any] = [
        AVFormatIDKey: Int(kAudioFormatLinearPCM),
        AVSampleRateKey: 44_100,
        AVNumberOfChannelsKey: 1,
        AVLinearPCMBitDepthKey: 16,
        AVLinearPCMIsFloatKey: false,
        AVLinearPCMIsBigEndianKey: false
    ]
}
