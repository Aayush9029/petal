import AVFoundation

/// Called on the queue that captures the audio.
typealias LevelHandler = @Sendable (Double) -> Void

/// One recording, from its preparation to its file. The capture runtime calls it on its state queue.
protocol AudioRecording: AnyObject {
    var url: URL { get }
    var captureDevice: AVCaptureDevice? { get }
    var isRecording: Bool { get }

    func start(
        levelHandler: @escaping LevelHandler,
        sampleProducer: AudioSampleProducer?,
        onInterruption: @escaping @Sendable () -> Void
    ) throws
    func stop() throws -> URL
    func discard()
}

extension AudioRecording {
    var captureDevice: AVCaptureDevice? { nil }
    var isRecording: Bool { true }
}
