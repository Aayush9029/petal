import AVFoundation
import CohereMetal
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
import TinyASR
import WhisperKit

actor SpeechEngine {
    private enum Backend {
        case tinyASR(TinyASREngine)
        case cohereNano(CohereMetal.Engine)
        case cohere(CoherePipeline, CoherePipeline.LoadedModels)
        case voxtral(FastVoxtralRealtimeEngine)
        case qwen(FastQwen3ASREngine)
        case unified(StreamingUnifiedAsrManager)
        case parakeet(AsrManager)
        case whisperMLX(WhisperMLXEngine)
        case whisper(WhisperKit)
    }

    private let backend: Backend
    private let spokenLanguages: Set<SpokenLanguage>
    private var isStreaming = false

    init(model: ModelOption) async throws {
        @Dependency(\.downloadClient) var downloads
        @Dependency(\.logClient) var log
        let start = ContinuousClock.now
        spokenLanguages = Set(model.spokenLanguages)
        guard let files = SpeechModelFiles(model), let directory = downloads.modelDirectoryURL(model) else {
            throw EngineError.unavailable(model)
        }

        switch files {
        case let .tinyASR(pack):
            backend = .tinyASR(try await TinyASREngine(folder: directory, pack: pack))
        case .cohereNano:
            let metalDir = CohereNanoExporter.isCacheValid(at: directory)
                ? directory
                : try CohereNanoExporter.ensureExported(from: directory)
            let engine = try CohereMetal.Engine(folder: metalDir)
            try? engine.keepWarm()
            backend = .cohereNano(engine)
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
            try await pipeline.prewarm(models: models)
            backend = .cohere(pipeline, models)
        case .qwen:
            let qwen = try FastQwen3ASREngine(modelDir: directory)
            await qwen.warmup()
            backend = .qwen(qwen)
        case .voxtral:
            let voxtral = try FastVoxtralRealtimeEngine(modelDir: directory)
            await voxtral.warmup()
            backend = .voxtral(voxtral)
        case let .unified(artifacts):
            let manager = artifacts.makeManager()
            try await manager.loadModels(from: directory)
            backend = .unified(manager)
        case let .parakeet(version):
            // FluidAudio's remote loader also fetches an optional CTC head.
            let models = try await AsrModels.loadLocalAsync(
                from: directory,
                version: version
            )
            let manager = AsrManager(
                config: ASRConfig(streamingThreshold: 9_600_000, seamGapRepair: false)
            )
            try await manager.loadModels(models)
            backend = .parakeet(manager)
        case .whisperKit:
            if let tokenizerDir = SpeechModelFiles.whisperTokenizerDirectory(in: directory) {
                do {
                    backend = .whisperMLX(try WhisperMLXEngine(modelDirectory: directory, tokenizerDirectory: tokenizerDir))
                } catch {
                    log.debug("MLXClient", "WhisperMLXEngine unavailable (\(error)), falling back to WhisperKit.")
                    backend = .whisper(try await Self.loadWhisper(from: directory))
                }
            } else {
                backend = .whisper(try await Self.loadWhisper(from: directory))
            }
        }
        log.debug("MLXClient", "Prepared \(model.rawValue) in \(start.duration(to: .now)).")
    }

    private static func loadWhisper(from directory: URL) async throws -> WhisperKit {
        guard let source = SpeechModelFiles.whisperTokenizerDirectory(in: directory) else {
            throw EngineError.unavailable(.whisperLargeV3Turbo)
        }
        // WhisperKit falls back to the Hub on a tokenizer read or parse failure.
        // Validate a private copy so uninstalling the model cannot race its second read.
        let snapshot = URL.temporaryDirectory.appending(component: UUID().uuidString)
        let files = FileManager.default
        try files.createDirectory(at: snapshot, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: snapshot) }
        for name in ["tokenizer.json", "tokenizer_config.json", "config.json"] {
            let file = source.appending(component: name)
            if files.fileExists(atPath: file.path) {
                try files.copyItem(at: file, to: snapshot.appending(component: name))
            }
        }
        _ = try await AutoTokenizerWrapper.from(modelFolder: snapshot)
        return try await WhisperKit(modelFolder: directory.path, tokenizerFolder: snapshot, download: false)
    }

    func keepWarm() {
        guard case let .cohereNano(engine) = backend else { return }
        try? engine.keepWarm()
    }

    func releaseMemory() async {
        switch backend {
        case let .qwen(model):
            await model.releaseMemory()
        case let .voxtral(model):
            await model.releaseMemory()
        default:
            break
        }
    }

    private var language: SpokenLanguage? {
        @SharedReader(.spokenLanguageCode) var code
        guard let choice = SpokenLanguage(rawValue: code), spokenLanguages.contains(choice) else { return nil }
        return choice
    }

    private var cohereLanguage: SpokenLanguage {
        SpokenLanguage.cohereLanguage(chosen: language)
    }

    func transcribe(_ url: URL) async throws -> String {
        switch backend {
        case let .tinyASR(engine):
            let code = SpokenLanguage.tinyASRLanguage(chosen: language, pack: engine.pack).code
            return try TinyASREngine.transcribeFile { receive in
                try AudioConverter().resampleAudioFile(url, emit: receive)
            } decode: { samples in
                try engine.transcribe(samples, language: code)
            }
        case let .cohereNano(engine):
            let samples = try AudioConverter().resampleAudioFile(url)
            let (text, _) = try engine.transcribe(samples, mode: .verbatim, language: cohereLanguage.code)
            return text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        case let .cohere(pipeline, models):
            let samples = try AudioConverter().resampleAudioFile(url)
            let result = try await pipeline.transcribeLong(
                audio: samples,
                models: models,
                language: CohereAsrConfig.Language(rawValue: cohereLanguage.code) ?? .english
            )
            return result.text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        case let .voxtral(model):
            return try model.transcribe(url: url)
        case let .qwen(model):
            // Fourier is English-only, so pin it instead of auto-detecting.
            return try await model.transcribe(url: url, language: spokenLanguages.isEmpty ? "English" : language?.name)
        case let .unified(manager):
            let samples = try AudioConverter().resampleAudioFile(url)
            let text = try await manager.transcribeOffline(samples)
            return text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        case let .parakeet(manager):
            let samples = try AudioConverter().resampleAudioFile(url)
            var state = try TdtDecoderState(decoderLayers: await manager.decoderLayerCount)
            let result = try await manager.transcribe(samples, decoderState: &state)
            return result.text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        case let .whisperMLX(engine):
            return try engine.transcribe(url: url, languageCode: language?.code)
        case let .whisper(whisper):
            // Without language detection WhisperKit prefills the English token and translates speech.
            let language = language
            let options = DecodingOptions(
                language: language?.code,
                temperatureFallbackCount: 2,
                detectLanguage: language == nil,
                firstTokenLogProbThreshold: nil,
                chunkingStrategy: .vad
            )
            nonisolated(unsafe) let instance = whisper
            let results = try await instance.transcribe(audioPath: url.path, decodeOptions: options)
            return results.map(\.text).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    func transcribe(
        _ audio: AudioSampleStream, onPartial: @escaping @Sendable (String) async -> Void
    ) async throws -> String {
        guard case let .unified(manager) = backend, !isStreaming else { throw EngineError.streamUnavailable }
        isStreaming = true
        defer { isStreaming = false }
        do {
            try await manager.reset()
            var previous = ""
            for try await samples in audio {
                try Task.checkCancellation()
                guard !samples.isEmpty else { continue }
                try await manager.appendAudio(Self.pcmBuffer(samples))
                try await manager.processBufferedAudio()
                _ = await manager.consumeTokenTimings()
                let partial = await manager.getPartialTranscript()
                if previous != partial {
                    previous = partial
                    await onPartial(partial)
                }
            }
            try Task.checkCancellation()
            let final = try await manager.finish()
            try Task.checkCancellation()
            try await manager.reset()
            return final
        } catch {
            await withErrorReporting { try await manager.reset() }
            throw error
        }
    }

    private static func pcmBuffer(_ samples: [Float]) throws -> AVAudioPCMBuffer {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: Double(speechSampleRate), channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
              let channel = buffer.floatChannelData?[0]
        else { throw EngineError.streamUnavailable }
        samples.withUnsafeBufferPointer { channel.update(from: $0.baseAddress!, count: $0.count) }
        buffer.frameLength = AVAudioFrameCount(samples.count)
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
