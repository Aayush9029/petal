import FluidAudio
import Foundation

/// One latency tier for each model keeps the model picker simple and avoids downloading unused encoders.
package struct UnifiedModelArtifacts: Sendable {
    let config: UnifiedConfig
    let precision: UnifiedEncoderPrecision
    let displayName: String
    let subfolder: String?
    let receiptName: String

    static let parakeet = UnifiedModelArtifacts(
        config: UnifiedConfig(chunkFrames: 7, rightFrames: 1),
        precision: .int8,
        displayName: "Parakeet Unified",
        subfolder: nil,
        receiptName: ".petal-unified-640ms-int8.json"
    )

    /// The int8 Nemotron encoder loses accuracy in French, so this model uses fp16.
    static let nemotron = UnifiedModelArtifacts(
        config: UnifiedConfig(chunkFrames: 7, rightFrames: 7, family: .nemotronMultilingual(.auto)),
        precision: .fp16,
        displayName: "Nemotron Unified",
        subfolder: "coreml",
        receiptName: ".petal-nemotron-unified-1120ms-fp16.json"
    )

    var receipt: DownloadReceipt {
        let family = config.family
        return DownloadReceipt(
            fileName: receiptName,
            modelName: displayName,
            requiredFiles: [
                family.streamingEncoderFile(precision: precision, contextSuffix: config.contextSuffix),
                family.decoderFile,
                family.jointDecisionFile,
                family.vocab,
                family.metadata,
            ]
        )
    }

    var directory: URL {
        AsrModels.defaultCacheDirectory().deletingLastPathComponent()
            .appendingPathComponent(config.family.repo.folderName, isDirectory: true)
    }

    package func makeManager() -> StreamingUnifiedAsrManager {
        StreamingUnifiedAsrManager(config: config, encoderPrecision: precision)
    }
}
