import FluidAudio
import Foundation
import Shared
import TinyASR
import VoxtralCore

package enum SpeechModelFiles: Sendable {
    case cohereNano(HubRepository)
    case tinyASR(TinyASRPack)
    case cohere(CohereModelArtifacts)
    case qwen(HubRepository, revision: String = "main", subfolder: String? = nil)
    case voxtral(HubRepository)
    case unified(UnifiedModelArtifacts)
    case parakeet(AsrModelVersion)
    case whisperKit

    package init?(_ model: ModelOption) {
        let repository = HubRepository(model.descriptor.repoID)
        switch model {
        case .appleSpeech:
            return nil
        case .cohereTranscribe2Nano: self = .cohereNano(repository)
        case .telegramTinyASR: self = .tinyASR(.recommended)
        case .telegramTinyASRLatin: self = .tinyASR(.enEsItPt)
        case .cohereTranscribe: self = .cohere(.q8)
        case .qwen3ASR17B8bit: self = .qwen(repository)
        case .orukFourier2B8bit:
            self = .qwen(repository, revision: "1c5ad7635cbdc698778eab92ae7a202c60329097", subfolder: "mlx/8bit")
        case .mini3b8bit: self = .voxtral(repository)
        case .parakeetUnified06B: self = .unified(.parakeet)
        case .nemotronUnified06B: self = .unified(.nemotron)
        case .parakeetTDT06BV3: self = .parakeet(.v3)
        case .parakeetTDTCTC110M: self = .parakeet(.tdtCtc110m)
        case .whisperLargeV3Turbo: self = .whisperKit
        }
    }

    var directory: URL {
        switch self {
        case let .cohereNano(repository), let .qwen(repository, _, _), let .voxtral(repository):
            repository.localDirectory
        case let .tinyASR(pack):
            HubRepository(pack.repository + (pack == .enEsItPt ? "--en-es-it-pt" : "")).localDirectory
        case .cohere:
            HubRepository(ModelOption.cohereTranscribe.descriptor.repoID).localDirectory
        case let .unified(artifacts): artifacts.directory
        case let .parakeet(version): AsrModels.defaultCacheDirectory(for: version)
        case .whisperKit:
            ModelDownloader.modelsDirectory
                .appending(path: ModelOption.whisperLargeV3Turbo.descriptor.repoID)
                .appending(component: Self.whisperVariant)
        }
    }

    var installedDirectory: URL? {
        switch self {
        // A subfolder export must not match the repository's root checkpoint in the Hub cache.
        case let .qwen(repository, _, nil), let .voxtral(repository):
            repository.installedDirectory(where: isComplete)
        default:
            isComplete(at: directory) ? directory : nil
        }
    }

    func isComplete(at directory: URL) -> Bool {
        if case .whisperKit = self, Self.whisperTokenizerDirectory(in: directory) == nil { return false }
        return hasRepositoryFiles(at: directory)
    }

    func download(repoID: String, progress: @escaping DownloadProgressCallback) async throws {
        if installedDirectory != nil {
            progress(1, "Model already downloaded")
            return
        }
        progress(0, "Downloading model files...")
        if !hasRepositoryFiles(at: directory) {
            let source = source
            try await ModelDownloader.downloadFromHuggingFace(
                repoId: repoID, revision: source.revision, subfolder: source.subfolder,
                destination: directory, fileFilter: source.includes, progress: progress
            )
            try receipt?.record(at: directory)
        }
        if case .whisperKit = self, Self.whisperTokenizerDirectory(in: directory) == nil {
            try await ModelDownloader.downloadFromHuggingFace(
                repoId: Self.whisperTokenizer, subfolder: nil,
                destination: ModelDownloader.modelsDirectory.appending(path: Self.whisperTokenizer),
                fileFilter: Self.tokenizerFiles.contains, progress: progress
            )
        }
        guard installedDirectory != nil else {
            throw DownloadClientFailure.failed("Downloaded model files were not detected in cache.")
        }
        progress(1, "Download complete")
    }

    private var receipt: DownloadReceipt? {
        switch self {
        case let .tinyASR(pack): Self.tinyASRReceipt(pack)
        case let .cohere(artifacts): artifacts.receipt
        case let .unified(artifacts): artifacts.receipt
        case .cohereNano, .qwen, .voxtral, .parakeet, .whisperKit: nil
        }
    }

    private var source: (revision: String, subfolder: String?, includes: ((String) -> Bool)?) {
        switch self {
        case let .tinyASR(pack):
            (pack.revision, pack.subfolder, Self.tinyASRReceipt(pack).includes)
        case .cohereNano: ("main", nil, Self.cohereNanoFiles.contains)
        case let .cohere(artifacts): ("main", nil, artifacts.receipt.includes)
        case let .unified(artifacts): ("main", artifacts.subfolder, artifacts.receipt.includes)
        case let .qwen(_, revision, subfolder): (revision, subfolder, ModelWeights.isModelFile)
        case .voxtral: ("main", nil, ModelWeights.isModelFile)
        // The v3 repository also ships several GB of unused encoder variants.
        case .parakeet(.v3): ("main", nil, Self.parakeetFiles(.v3).coversPath)
        case .parakeet: ("main", nil, nil)
        case .whisperKit: ("main", Self.whisperVariant, nil)
        }
    }

    /// Whisper also needs a tokenizer from another repository.
    private func hasRepositoryFiles(at directory: URL) -> Bool {
        func hasContents(_ name: String) -> Bool { ModelWeights.hasContents(directory.appending(path: name)) }
        func exists(_ name: String) -> Bool { FileManager.default.fileExists(atPath: directory.appending(path: name).path) }

        switch self {
        case let .tinyASR(pack):
            return Self.tinyASRReceipt(pack).matches(directory)
        case .cohereNano:
            return Self.cohereNanoFiles.allSatisfy(hasContents) && !ModelWeights.hasIncompleteTransfer(at: directory)
        case let .cohere(artifacts):
            return artifacts.receipt.matches(directory)
        case let .unified(artifacts):
            return artifacts.receipt.matches(directory)
        case .qwen:
            return hasContents("vocab.json") && (hasContents("tokenizer.json") || hasContents("merges.txt"))
                && hasContents("tokenizer_config.json") && ModelWeights.areComplete(at: directory)
        case .voxtral:
            return hasContents("tekken.json") && ModelWeights.areComplete(at: directory)
        case let .parakeet(version):
            return Self.parakeetFiles(version).allSatisfy(exists) && !ModelWeights.hasIncompleteTransfer(at: directory)
        case .whisperKit:
            return ["MelSpectrogram", "AudioEncoder", "TextDecoder"].allSatisfy { name in
                exists("\(name).mlmodelc") || exists("\(name).mlpackage/Data/com.apple.CoreML/model.mlmodel")
            } && !ModelWeights.hasIncompleteTransfer(at: directory)
        }
    }

    private static let cohereNanoFiles: Set<String> = ["index.json", "vocab.json", "weights.bin"]

    static func tinyASRReceipt(_ pack: TinyASRPack) -> DownloadReceipt {
        DownloadReceipt(
            fileName: ".petal-tinyasr-\(pack.revision).json",
            modelName: "Telegram TinyASR",
            requiredFiles: pack.files
        )
    }

    private static func parakeetFiles(_ version: AsrModelVersion) -> Set<String> {
        let bundles = version == .v3 ? ModelNames.ASR.requiredModelsV3() : ModelNames.ASR.requiredModelsFused
        return bundles.union([ModelNames.ASR.vocabularyFile])
    }

    private static let whisperVariant = "openai_whisper-large-v3_turbo_954MB"
    private static let whisperTokenizer = "openai/whisper-large-v3"
    private static let tokenizerFiles: Set<String> = ["tokenizer.json", "tokenizer_config.json"]

    package static func whisperTokenizerDirectory(in modelDirectory: URL) -> URL? {
        let models = ModelDownloader.modelsDirectory
        let folders = [
            models.appending(path: whisperTokenizer), models.deletingLastPathComponent(),
            modelDirectory, modelDirectory.appending(path: "models").appending(path: whisperTokenizer),
        ]
        return folders.first { folder in
            tokenizerFiles.allSatisfy { file in
                ModelWeights.hasContents(folder.appending(path: file)) &&
                    !FileManager.default.fileExists(atPath: folder.appending(path: file + ".aria2").path)
            }
        }
    }
}
