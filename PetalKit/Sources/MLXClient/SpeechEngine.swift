import AVFoundation
import CoreML
import Dependencies
import DownloadClient
import FluidAudio
import Foundation
import LogClient
import MLX
import MLXAudioCore
import MLXAudioSTT
import Shared
import Sharing
import WhisperKit

actor SpeechEngine {
    private enum Backend {
        case cohere(CoherePipeline, CoherePipeline.LoadedModels)
        case voxtral(VoxtralRealtimeModel)
        case qwen(Qwen3ASRModel)
        case unified(StreamingUnifiedAsrManager)
        case parakeet(AsrManager, decoderLayers: Int)
        case whisper(WhisperKit)
    }

    private let backend: Backend
    private var isStreaming = false
    private var unifiedNeedsReset = false

    private static let speechPCMFormat = AVAudioFormat(
        standardFormatWithSampleRate: Double(speechSampleRate),
        channels: 1
    )!

    // Long recordings above 30 minutes stay disk-backed for Parakeet to cap peak RAM.
    private static let maxInMemoryParakeetDurationSeconds: Double = 1_800

    init(model: ModelOption) async throws {
        @Dependency(\.downloadClient) var downloads
        @Dependency(\.logClient) var log
        let start = ContinuousClock.now
        guard let files = SpeechModelFiles(model), let directory = downloads.modelDirectoryURL(model) else {
            throw EngineError.unavailable(model)
        }

        switch files {
        case let .cohere(artifacts):
            let models = try await CoherePipeline.loadModels(
                encoderDir: artifacts.encoderDirectory(in: directory),
                decoderDir: artifacts.decoderDirectory(in: directory),
                vocabDir: artifacts.vocabDirectory(in: directory),
                decoderVariant: .v3,
                // On the GPU the INT8 encoder expands to ~10 GB; an ANE decoder adds ~9 s to the first call.
                encoderComputeUnits: .cpuAndNeuralEngine,
                decoderComputeUnits: .all
            )
            let pipeline = CoherePipeline()
            _ = try await pipeline.transcribe(
                audio: [Float](repeating: 0, count: speechSampleRate / 10),
                models: models,
                maxNewTokens: 1
            )
            backend = .cohere(pipeline, models)
        case .qwen:
            let qwen = try await Qwen3ASRModel.fromModelDirectory(directory)
            _ = qwen.generate(audio: Self.warmupAudio, maxTokens: 2)
            backend = .qwen(qwen)
        case .voxtral:
            let voxtral = try VoxtralRealtimeModel.fromDirectory(directory)
            _ = voxtral.generate(audio: Self.warmupAudio, generationParameters: STTGenerateParameters(maxTokens: 2))
            backend = .voxtral(voxtral)
        case let .unified(artifacts):
            let manager = artifacts.makeManager()
            try await manager.loadModels(from: directory)
            backend = .unified(manager)
        case let .parakeet(version):
            // FluidAudio's remote loader also fetches an optional CTC head.
            let models = try AsrModels.loadLocal(from: directory, version: version)
            let manager = AsrManager(config: .default)
            try await manager.loadModels(models)
            let decoderLayers = await manager.decoderLayerCount
            backend = .parakeet(manager, decoderLayers: decoderLayers)
        case .whisperKit:
            backend = .whisper(try await Self.loadWhisper(from: directory))
        }
        log.debug("MLXClient", "Prepared \(model.rawValue) in \(start.duration(to: .now)).")
    }

    private static func loadWhisper(from directory: URL) async throws -> WhisperKit {
        guard let source = SpeechModelFiles.whisperTokenizerDirectory(in: directory) else {
            throw EngineError.unavailable(.whisperLargeV3Turbo)
        }
        // Load the local tokenizer once in parallel with CoreML model loading.
        // Assigning a placeholder before `loadModels()` skips WhisperKit's internal Hub-fallback tokenizer read.
        let whisper = try await WhisperKit(
            modelFolder: directory.path,
            tokenizerFolder: source,
            verbose: false,
            load: false,
            download: false
        )
        whisper.tokenizer = PlaceholderWhisperTokenizer()
        nonisolated(unsafe) let instance = whisper
        async let rawTokenizer = AutoTokenizerWrapper.from(modelFolder: source)
        async let modelsLoaded: Void = instance.loadModels()
        let (tokenizer, _) = try await (rawTokenizer, modelsLoaded)
        instance.tokenizer = LocalWhisperTokenizer(tokenizer: tokenizer)
        if let logitsDim = instance.textDecoder.logitsSize {
            instance.textDecoder.isModelMultilingual = logitsDim != 51_864
        }
        return instance
    }

    // MLX compiles kernels lazily on first inference; a short clip compiles encoder and decoder kernels with minimal waste.
    private static var warmupAudio: MLXArray { MLXArray.zeros([speechSampleRate / 4], dtype: .float32) }

    private var language: SpokenLanguage? {
        @SharedReader(.spokenLanguageCode) var code
        return SpokenLanguage(rawValue: code)
    }

    private var cohereLanguage: CohereAsrConfig.Language {
        if let code = language?.code, let mapped = CohereAsrConfig.Language(rawValue: code) {
            return mapped
        }
        return .english
    }

    func transcribe(_ url: URL) async throws -> String {
        if case let .parakeet(manager, decoderLayers) = backend,
           let duration = FastAudioLoader.wavDurationSeconds(at: url),
           duration > Self.maxInMemoryParakeetDurationSeconds
        {
            var state = try TdtDecoderState(decoderLayers: decoderLayers)
            let result = try await manager.transcribe(url, decoderState: &state)
            return result.text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }
        let samples = try FastAudioLoader.loadMono16kFloatSamples(from: url)
        return try await transcribe(samples)
    }

    func transcribe(_ samples: [Float]) async throws -> String {
        switch backend {
        case let .cohere(pipeline, models):
            let result = try await pipeline.transcribeLong(
                audio: samples,
                models: models,
                language: cohereLanguage
            )
            return result.text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        case let .voxtral(model):
            return model.generate(audio: MLXArray(samples)).text.trimmingCharacters(in: .whitespacesAndNewlines)
        case let .qwen(model):
            // The default 20-minute context hallucinates repetitions on long recordings.
            let result = model.generate(audio: MLXArray(samples), language: language?.name, chunkDuration: 30)
            return result.text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        case let .unified(manager):
            return try await transcribeUnifiedSamples(samples, manager: manager)
        case let .parakeet(manager, decoderLayers):
            var state = try TdtDecoderState(decoderLayers: decoderLayers)
            let result = try await manager.transcribe(samples, decoderState: &state)
            return result.text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        case let .whisper(whisper):
            // Without language detection WhisperKit prefills the English token and translates speech.
            let language = language
            let options = DecodingOptions(language: language?.code, detectLanguage: language == nil)
            nonisolated(unsafe) let instance = whisper
            let results = try await instance.transcribe(audioArray: samples, decodeOptions: options)
            return results.map(\.text).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    private func transcribeUnifiedSamples(_ samples: [Float], manager: StreamingUnifiedAsrManager) async throws -> String {
        guard !isStreaming else { throw EngineError.streamUnavailable }
        isStreaming = true
        defer { isStreaming = false }
        do {
            if unifiedNeedsReset {
                try await manager.reset()
            }
            unifiedNeedsReset = true
            let chunkSize = speechSampleRate * 60
            var offset = 0
            while offset < samples.count {
                try Task.checkCancellation()
                let end = min(offset + chunkSize, samples.count)
                let buffer = try Self.pcmBuffer(samples, range: offset..<end)
                try await manager.appendAudio(buffer)
                if end < samples.count {
                    try await manager.processBufferedAudio()
                }
                offset = end
            }
            try Task.checkCancellation()
            let final = try await manager.finish()
            try Task.checkCancellation()
            return final
        } catch {
            try? await manager.reset()
            unifiedNeedsReset = false
            throw error
        }
    }

    func transcribe(
        _ audio: AudioSampleStream, onPartial: @escaping @Sendable (String) async -> Void
    ) async throws -> String {
        guard case let .unified(manager) = backend, !isStreaming else { throw EngineError.streamUnavailable }
        isStreaming = true
        defer { isStreaming = false }
        do {
            if unifiedNeedsReset {
                try await manager.reset()
            }
            unifiedNeedsReset = true
            var previous = ""
            var chunksProcessed = 0
            for try await samples in audio {
                try Task.checkCancellation()
                guard !samples.isEmpty else { continue }
                try await manager.appendAudio(Self.pcmBuffer(samples, range: 0..<samples.count))
                try await manager.processBufferedAudio()
                chunksProcessed += 1
                if chunksProcessed.isMultiple(of: 32) {
                    _ = await manager.consumeTokenTimings()
                }
                let partial = await manager.getPartialTranscript()
                if previous != partial {
                    previous = partial
                    await onPartial(partial)
                }
            }
            try Task.checkCancellation()
            let final = try await manager.finish()
            try Task.checkCancellation()
            return final
        } catch {
            try? await manager.reset()
            unifiedNeedsReset = false
            throw error
        }
    }

    private static func pcmBuffer(_ samples: [Float], range: Range<Int>) throws -> AVAudioPCMBuffer {
        let count = range.count
        guard count > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: speechPCMFormat, frameCapacity: AVAudioFrameCount(count)),
              let channel = buffer.floatChannelData?[0]
        else { throw EngineError.streamUnavailable }
        samples.withUnsafeBufferPointer { source in
            channel.update(from: source.baseAddress! + range.lowerBound, count: count)
        }
        buffer.frameLength = AVAudioFrameCount(count)
        return buffer
    }
}

private enum EngineError: LocalizedError {
    case unavailable(ModelOption)
    case streamUnavailable

    var errorDescription: String? {
        switch self {
        case let .unavailable(model): "\(model.displayName) is unavailable."
        case .streamUnavailable: "Transcription pipeline is not available."
        }
    }
}
