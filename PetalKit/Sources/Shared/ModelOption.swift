import Foundation
import Speech
import TinyASR

public enum ModelProvider: String, Sendable, Equatable {
    case voxtralCore = "Voxtral Core"
    case appleSpeech = "Apple Speech"
    case cohere = "Cohere"
    case telegram = "Telegram"
    case nvidia = "NVIDIA"
    case whisperKit = "WhisperKit"
    case mlxAudio = "MLX Audio"
}

public struct ModelDescriptor: Sendable, Equatable {
    public enum Languages: Sendable, Equatable {
        /// The model follows the languages of macOS.
        case system
        case english
        case detected(count: Int)
        case selectable(count: Int)
    }

    public let repoID: String
    public let name: String
    /// For a narrow line that shows the logo of the provider.
    public let shortName: String
    public let summary: String
    public let size: String?
    public let provider: ModelProvider
    public let languages: Languages
    public let transcribesLive: Bool
    public let recommended: Bool
    public let speedScore: Int
    public let smartScore: Int
}

public enum ModelOption: String, CaseIterable, Identifiable, Sendable {
    case appleSpeech = "apple-speech"
    case cohereTranscribe2Nano = "cohere-transcribe-2.0-nano"
    case telegramTinyASR = "telegram-tinyasr"
    case telegramTinyASRLatin = "telegram-tinyasr-en-es-it-pt"
    case cohereTranscribe = "cohere-transcribe"
    case qwen3ASR17B8bit = "qwen3-asr-1.7b-8bit"
    case orukFourier2B8bit = "oruk-fourier-2b-8bit"
    case parakeetUnified06B = "parakeet-unified-en-0.6b"
    case nemotronUnified06B = "nemotron-unified-0.6b"
    case parakeetTDT06BV3 = "parakeet-tdt-0.6b-v3"
    case parakeetTDTCTC110M = "parakeet-tdt-ctc-110m"
    case whisperLargeV3Turbo = "whisper-large-v3-turbo"
    case mini3b8bit = "voxtral-realtime-4b-2602-4bit"

    private static let displayOrder: [Self] = [
        .telegramTinyASR, .telegramTinyASRLatin, .appleSpeech, .cohereTranscribe2Nano, .cohereTranscribe, .parakeetTDTCTC110M,
        .qwen3ASR17B8bit, .orukFourier2B8bit,
        .parakeetUnified06B, .nemotronUnified06B, .parakeetTDT06BV3, .whisperLargeV3Turbo, .mini3b8bit,
    ]

    public static let allCases: [Self] = displayOrder.filter(\.isSupportedOnCurrentDevice)

    public static let defaultOption: Self = .parakeetTDTCTC110M

    package var isSupportedOnCurrentDevice: Bool {
        switch self {
        case .appleSpeech:
            if #available(macOS 26, *) { return SpeechTranscriber.isAvailable }
            return false
        case .telegramTinyASRLatin:
            return TinyASRPack.supportsMetal
        case .telegramTinyASR:
            #if arch(arm64)
                return true
            #else
                return false
            #endif
        case .cohereTranscribe2Nano:
            #if arch(arm64)
                if #available(macOS 26, *) { return true }
            #endif
            return false
        default:
            return true
        }
    }

    public var id: String {
        rawValue
    }

    public var descriptor: ModelDescriptor {
        switch self {
        case .appleSpeech:
            return ModelDescriptor(
                repoID: "apple/speech-transcriber",
                name: "Apple Speech",
                shortName: "Speech",
                summary: "Uses Apple's on-device Speech framework. No model download required.",
                size: nil,
                provider: .appleSpeech,
                languages: .system,
                transcribesLive: false,
                recommended: false,
                speedScore: 5,
                smartScore: 3
            )
        case .telegramTinyASR:
            return ModelDescriptor(
                repoID: TinyASRPack.recommended.repository,
                name: "Telegram TinyASR",
                shortName: "TinyASR",
                summary: TinyASRPack.recommended == .enRuUk
                    ? "English, Russian, and Ukrainian dictation with Metal 4."
                    : "English, Russian, and Ukrainian dictation with Core ML.",
                size: TinyASRPack.recommended == .enRuUk ? "~32 MB" : "~93 MB",
                provider: .telegram,
                languages: .selectable(count: TinyASRPack.recommended.languages.count),
                transcribesLive: false,
                recommended: false,
                speedScore: 5,
                smartScore: 3
            )
        case .telegramTinyASRLatin:
            return ModelDescriptor(
                repoID: TinyASRPack.enEsItPt.repository,
                name: "Telegram TinyASR Latin",
                shortName: "TinyASR Latin",
                summary: "English, Spanish, Italian, and Portuguese dictation with Metal 4.",
                size: "~31 MB",
                provider: .telegram,
                languages: .selectable(count: TinyASRPack.enEsItPt.languages.count),
                transcribesLive: false,
                recommended: false,
                speedScore: 5,
                smartScore: 3
            )
        case .cohereTranscribe2Nano:
            return ModelDescriptor(
                repoID: "Aayush9029/cohere-transcribe-2.0-nano-metal",
                name: "Cohere Transcribe 2.0 Nano",
                shortName: "Transcribe Nano",
                summary: "Ultra-fast 14-language dictation with automatic language detection on hand-written Metal 4 kernels.",
                size: "~845 MB",
                provider: .cohere,
                languages: .selectable(count: 14),
                transcribesLive: false,
                recommended: true,
                speedScore: 5,
                smartScore: 5
            )
        case .cohereTranscribe:
            return ModelDescriptor(
                repoID: "FluidInference/cohere-transcribe-03-2026-coreml",
                name: "Cohere Transcribe 2B",
                shortName: "Transcribe 2B",
                summary: "High-accuracy multilingual dictation in 14 languages, running on Apple's Neural Engine.",
                size: "~2.2 GB",
                provider: .cohere,
                languages: .selectable(count: 14),
                transcribesLive: false,
                recommended: true,
                speedScore: 4,
                smartScore: 5
            )
        case .qwen3ASR17B8bit:
            return ModelDescriptor(
                repoID: "mlx-community/Qwen3-ASR-1.7B-8bit",
                name: "Qwen3 ASR 1.7B",
                shortName: "Qwen3 1.7B",
                summary: "The most accurate open model on the Open ASR Leaderboard, with 30 languages and automatic language detection.",
                size: "~2.5 GB",
                provider: .mlxAudio,
                languages: .selectable(count: 30),
                transcribesLive: false,
                recommended: false,
                speedScore: 3,
                smartScore: 5
            )
        case .orukFourier2B8bit:
            return ModelDescriptor(
                repoID: "oruk/oruk-fourier-2b",
                name: "Oruk Fourier 2B",
                shortName: "Fourier 2B",
                summary: "High-accuracy English speech recognition (noncommercial, CC BY-NC 4.0).",
                size: "~2.5 GB",
                provider: .mlxAudio,
                languages: .english,
                transcribesLive: false,
                recommended: false,
                speedScore: 3,
                smartScore: 5
            )
        case .parakeetUnified06B:
            return ModelDescriptor(
                repoID: "FluidInference/parakeet-unified-en-0.6b-coreml",
                name: "Parakeet Unified 0.6B",
                shortName: "Parakeet Unified",
                summary: "Live English transcription as you speak, running locally on Apple Silicon.",
                size: "~625 MB",
                provider: .nvidia,
                languages: .english,
                transcribesLive: true,
                recommended: false,
                speedScore: 5,
                smartScore: 3
            )
        case .nemotronUnified06B:
            return ModelDescriptor(
                repoID: "FluidInference/nemotron-labs-unified-asr-0.6b-coreml",
                name: "Nemotron Unified 0.6B",
                shortName: "Nemotron",
                summary: "NVIDIA's newest live model. It transcribes as you speak in 25 European languages, with automatic language detection.",
                size: "~1.2 GB",
                provider: .nvidia,
                languages: .detected(count: 25),
                transcribesLive: true,
                recommended: false,
                speedScore: 5,
                smartScore: 4
            )
        case .parakeetTDT06BV3:
            return ModelDescriptor(
                repoID: "FluidInference/parakeet-tdt-0.6b-v3-coreml",
                name: "Parakeet 0.6B V3",
                shortName: "Parakeet V3",
                summary: "Fast multilingual transcription in 25 European languages, such as German, French, and Spanish, with automatic language detection.",
                size: "~485 MB",
                provider: .nvidia,
                languages: .detected(count: 25),
                transcribesLive: false,
                recommended: false,
                speedScore: 5,
                smartScore: 4
            )
        case .parakeetTDTCTC110M:
            return ModelDescriptor(
                repoID: "FluidInference/parakeet-tdt-ctc-110m-coreml",
                name: "Parakeet 110M",
                shortName: "Parakeet 110M",
                summary: "Ultra-light hybrid TDT-CTC model with a fused encoder for near-instant English dictation.",
                size: "~455 MB",
                provider: .nvidia,
                languages: .english,
                transcribesLive: false,
                recommended: true,
                speedScore: 5,
                smartScore: 2
            )
        case .whisperLargeV3Turbo:
            return ModelDescriptor(
                repoID: "argmaxinc/whisperkit-coreml",
                name: "Whisper Large V3 Turbo",
                shortName: "V3 Turbo",
                summary: "OpenAI's speed-optimized Whisper with near-large accuracy across 99 languages.",
                size: "~1.1 GB",
                provider: .whisperKit,
                languages: .selectable(count: 99),
                transcribesLive: false,
                recommended: false,
                speedScore: 2,
                smartScore: 5
            )
        case .mini3b8bit:
            return ModelDescriptor(
                repoID: "mlx-community/Voxtral-Mini-4B-Realtime-2602-4bit",
                name: "Voxtral Realtime 4B",
                shortName: "Voxtral 4B",
                summary: "Mistral's latest streaming transcription model with 13-language support and sub-second delay.",
                size: "~3.2 GB",
                provider: .voxtralCore,
                languages: .detected(count: 13),
                transcribesLive: false,
                recommended: false,
                speedScore: 4,
                smartScore: 5
            )
        }
    }

    public var displayName: String {
        descriptor.name
    }

    public var shortName: String {
        descriptor.shortName
    }

    public var summary: String {
        descriptor.summary
    }

    public var sizeLabel: String? {
        descriptor.size
    }

    public var provider: ModelProvider {
        descriptor.provider
    }

    public var providerDisplayName: String {
        descriptor.provider.rawValue
    }

    public var isRecommended: Bool {
        descriptor.recommended
    }

    public var requiresDownload: Bool {
        self != .appleSpeech
    }

    public var supportsStreamingTranscription: Bool {
        descriptor.transcribesLive
    }

    public var supportsSpokenLanguageChoice: Bool {
        if case .selectable = descriptor.languages { return true }
        return false
    }

    public var languageCount: Int? {
        switch descriptor.languages {
        case .system: nil
        case .english: 1
        case let .detected(count), let .selectable(count): count
        }
    }

    public func supportsTranscriptionMode(_ mode: TranscriptionMode) -> Bool {
        mode == .verbatim
    }

    /// Accepts the IDs of earlier releases, and falls back when this Mac cannot run the model.
    public static func from(modelID: String) -> Self {
        let id = modelID
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let option = Self(rawValue: id)
            ?? displayOrder.first { $0.descriptor.repoID.lowercased() == id }
            ?? replacement(for: id)
            ?? .defaultOption
        if option.isSupportedOnCurrentDevice { return option }
        return option == .cohereTranscribe2Nano ? .cohereTranscribe : .defaultOption
    }

    private static func replacement(for retiredID: String) -> Self? {
        switch retiredID {
        case "apple-speech-transcriber", "speechtranscriber":
            .appleSpeech
        case "tinyasr-en-es-it-pt", "telegram-tinyasr-latin":
            .telegramTinyASRLatin
        case "tinyasr", "tiny-asr", "telegram-tinyasr-en-ru-uk", "telegrammessenger/tinyasr", "bitsbyteslab/tinyasr-coreml":
            .telegramTinyASR
        case "cohere-transcribe-nano", "cohere-nano", "cohere-2.0-nano", "coherelabs/cohere-transcribe-2.0-nano":
            .cohereTranscribe2Nano
        case "cohere-transcribe-2b", "cohere-transcribe-03-2026", "cohere-transcribe-q8",
             "cohere-transcribe-coreml", "coherelabs/cohere-transcribe-03-2026":
            .cohereTranscribe
        case "qwen3-asr-1.7b", "qwen3-asr-0.6b-4bit", "qwen3-asr-0.6b",
             "mlx-community/qwen3-asr-0.6b-4bit", "fluidinference/qwen3-asr-0.6b-coreml/f32",
             "fluidinference/qwen3-asr-0.6b-coreml/int8":
            .qwen3ASR17B8bit
        case "oruk-fourier-2b", "fourier-2b":
            .orukFourier2B8bit
        case "nemotron-unified", "nvidia/nemotron-labs-unified-asr-0.6b":
            .nemotronUnified06B
        case "mlx-community/parakeet-tdt-0.6b-v3":
            .parakeetTDT06BV3
        case "parakeet", "paracrete", "parakeet-tdt", "parakeet-tdt-0.6b", "parakeet-tdt-0.6b-v2",
             "fluidinference/parakeet-tdt-0.6b-v2-coreml", "parakeet-ctc", "parakeet-ctc-0.6b",
             "mlx-community/parakeet-ctc-0.6b":
            .parakeetUnified06B
        case "parakeet-flash":
            .parakeetTDTCTC110M
        case "whisper-large-v3-turbo-asr-fp16", "whisper-large-v3", "mlx-community/whisper-large-v3-turbo-asr-fp16",
             "whisper-tiny", "whisper-small", "openai_whisper-small_216mb", "whisper-tiny-mlx",
             "mlx-community/whisper-tiny-mlx":
            .whisperLargeV3Turbo
        case "mini-3b", "mlx-community/voxtral-mini-3b-2507-bf16":
            .mini3b8bit
        default:
            nil
        }
    }
}
