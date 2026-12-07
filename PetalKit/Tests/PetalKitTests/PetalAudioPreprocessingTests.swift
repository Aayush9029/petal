import AVFoundation
import Dependencies
import Foundation
import LogClient
@testable import MLXClient
import Shared
import Testing
@testable import TranscriptionClient

@Test(arguments: [40, 48])
func fileRecognitionUsesTheAudibleRangeBeforeChoosingASpeed(speechSeconds: Int) async throws {
    let source = try stereoFixture(speechSeconds: speechSeconds, paddingSeconds: 8)
    defer { try? FileManager.default.removeItem(at: source) }
    let generated = LockIsolated<URL?>(nil)
    let stages = LockIsolated<[TranscriptionStage]>([])
    let transcript = try await withDependencies {
        $0.defaultAppStorage = .inMemory
        $0.logClient.debug = { _, _ in }
        $0.mlxClient.transcribe = { url, model in
            #expect(model == .qwen3ASR17B8bit)
            generated.setValue(url)
            let file = try AVAudioFile(forReading: url)
            let rate = speechSeconds == 40 ? 1.0 : 1.1
            #expect(abs(Double(file.length) / file.processingFormat.sampleRate - Double(speechSeconds) / rate) < 0.001)
            #expect(file.processingFormat.channelCount == 2)
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 1))
            try file.read(into: buffer)
            let channels = try #require(buffer.floatChannelData)
            #expect(channels[0][0] == 0)
            #expect(channels[1][0] == 0.5)
            return "recognized"
        }
    } operation: {
        @Shared(.trimSilenceEnabled) var trim
        @Shared(.autoSpeedEnabled) var autoSpeed
        $trim.withLock { $0 = true }
        $autoSpeed.withLock { $0 = true }
        return try await TranscriptionClient.liveValue.transcribe(source, .qwen3ASR17B8bit) { stage in
            stages.withValue { $0.append(stage) }
        }
    }
    #expect(transcript == "recognized")
    #expect(stages.value == (speechSeconds == 40 ? [.trimming, .transcribing] : [.trimming, .speeding, .transcribing]))
    let prepared = try #require(generated.value)
    #expect(!FileManager.default.fileExists(atPath: prepared.path))
    #expect(FileManager.default.fileExists(atPath: source.path))
}

@Test
func silentAudioReturnsNoSpeechWithoutCallingARecognizer() async throws {
    let source = try stereoFixture(speechSeconds: 0, paddingSeconds: 1)
    defer { try? FileManager.default.removeItem(at: source) }
    let transcript = try await withDependencies {
        $0.defaultAppStorage = .inMemory
    } operation: {
        try await TranscriptionClient.liveValue.transcribe(source, .qwen3ASR17B8bit)
    }
    #expect(transcript.isEmpty)
}

@Test
func failedRecognitionDiscardsOnlyThePreparedAudio() async throws {
    let source = try stereoFixture(speechSeconds: 1, paddingSeconds: 1)
    defer { try? FileManager.default.removeItem(at: source) }
    let generated = LockIsolated<URL?>(nil)

    await #expect(throws: CancellationError.self) {
        try await withDependencies {
            $0.defaultAppStorage = .inMemory
            $0.logClient.error = { _, _ in }
            $0.mlxClient.transcribe = { url, _ in
                generated.setValue(url)
                throw CancellationError()
            }
        } operation: {
            @Shared(.trimSilenceEnabled) var trim
            $trim.withLock { $0 = true }
            return try await TranscriptionClient.liveValue.transcribe(source, .qwen3ASR17B8bit)
        }
    }
    let prepared = try #require(generated.value)
    #expect(!FileManager.default.fileExists(atPath: prepared.path))
    #expect(FileManager.default.fileExists(atPath: source.path))
}

private func stereoFixture(speechSeconds: Int, paddingSeconds: Int) throws -> URL {
    let sampleRate = 8_000
    let format = try #require(AVAudioFormat(standardFormatWithSampleRate: Double(sampleRate), channels: 2))
    let frames = UInt32(sampleRate * (paddingSeconds * 2 + speechSeconds))
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
    buffer.frameLength = frames
    let channels = try #require(buffer.floatChannelData)
    for frame in 0..<Int(frames) {
        channels[0][frame] = 0
        let second = frame / sampleRate
        channels[1][frame] = (paddingSeconds..<(paddingSeconds + speechSeconds)).contains(second) ? 0.5 : 0
    }
    let url = URL.temporaryDirectory.appending(path: "\(UUID()).wav")
    let file = try AVAudioFile(forWriting: url, settings: format.settings)
    try file.write(from: buffer)
    return url
}

@Test
func fastAudioLoaderMatchesAVAudioFileBitForBitFor16kInt16WAV() throws {
    let sampleRate = 16_000
    let frameCount = 4_000
    let settings: [String: Any] = [
        AVFormatIDKey: kAudioFormatLinearPCM,
        AVSampleRateKey: sampleRate,
        AVNumberOfChannelsKey: 1,
        AVLinearPCMBitDepthKey: 16,
        AVLinearPCMIsFloatKey: false,
        AVLinearPCMIsBigEndianKey: false,
    ]
    let url = URL.temporaryDirectory.appending(path: "fast-wav-\(UUID()).wav")
    defer { try? FileManager.default.removeItem(at: url) }

    do {
        let writer = try AVAudioFile(forWriting: url, settings: settings)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: writer.processingFormat, frameCapacity: AVAudioFrameCount(frameCount)))
        buffer.frameLength = AVAudioFrameCount(frameCount)
        let channel = try #require(buffer.floatChannelData?[0])
        for i in 0..<frameCount {
            channel[i] = Float(Int16(-32_768 + (i * 17) % 65_535)) / 32_768.0
        }
        try writer.write(from: buffer)
    }

    let reader = try AVAudioFile(forReading: url)
    let expectedBuffer = try #require(AVAudioPCMBuffer(pcmFormat: reader.processingFormat, frameCapacity: AVAudioFrameCount(reader.length)))
    try reader.read(into: expectedBuffer)
    let expected = Array(UnsafeBufferPointer(start: expectedBuffer.floatChannelData![0], count: Int(expectedBuffer.frameLength)))

    let fast = try FastAudioLoader.loadMono16kFloatSamples(from: url)
    #expect(fast == expected)
    let duration = try #require(FastAudioLoader.wavDurationSeconds(at: url))
    #expect(abs(duration - Double(frameCount) / Double(sampleRate)) < 0.0001)
}

@Test
func inMemorySamplePreparationHandlesSilenceTrimAndAutoSpeed() async throws {
    let sampleRate = 16_000
    let url = URL.temporaryDirectory.appending(path: "mem-prep-\(UUID()).wav")
    defer { try? FileManager.default.removeItem(at: url) }

    let paddingSeconds = 2
    let speechSeconds = 48
    let totalFrames = sampleRate * (paddingSeconds * 2 + speechSeconds)
    let settings: [String: Any] = [
        AVFormatIDKey: kAudioFormatLinearPCM,
        AVSampleRateKey: sampleRate,
        AVNumberOfChannelsKey: 1,
        AVLinearPCMBitDepthKey: 16,
        AVLinearPCMIsFloatKey: false,
        AVLinearPCMIsBigEndianKey: false,
    ]
    do {
        let writer = try AVAudioFile(forWriting: url, settings: settings)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: writer.processingFormat, frameCapacity: AVAudioFrameCount(totalFrames)))
        buffer.frameLength = AVAudioFrameCount(totalFrames)
        let channel = try #require(buffer.floatChannelData?[0])
        for i in 0..<totalFrames {
            let second = i / sampleRate
            channel[i] = (paddingSeconds..<(paddingSeconds + speechSeconds)).contains(second) ? 0.5 : 0
        }
        try writer.write(from: buffer)
    }

    let stages = LockIsolated<[TranscriptionStage]>([])
    let receivedCount = LockIsolated<Int>(0)
    let transcript = try await withDependencies {
        $0.defaultAppStorage = .inMemory
        $0.logClient.debug = { _, _ in }
        $0.mlxClient.transcribeSamples = { samples, model in
            #expect(model == .qwen3ASR17B8bit)
            receivedCount.setValue(samples.count)
            return "fast ok"
        }
    } operation: {
        @Shared(.trimSilenceEnabled) var trim
        @Shared(.autoSpeedEnabled) var autoSpeed
        $trim.withLock { $0 = true }
        $autoSpeed.withLock { $0 = true }
        return try await TranscriptionClient.liveValue.transcribe(url, .qwen3ASR17B8bit) { stage in
            stages.withValue { $0.append(stage) }
        }
    }

    #expect(transcript == "fast ok")
    #expect(stages.value == [.trimming, .speeding, .transcribing])
    let expectedFrames = Int(Double(speechSeconds * sampleRate) / 1.1)
    #expect(abs(receivedCount.value - expectedFrames) <= 1)
}
