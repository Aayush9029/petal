import FluidAudio
import Foundation

package struct CohereModelArtifacts: Sendable {
    package static let q8 = CohereModelArtifacts()

    private let variantFolder = "q8"

    var receipt: DownloadReceipt {
        DownloadReceipt(
            fileName: ".petal-cohere-q8-v3.json",
            modelName: "Cohere Transcribe",
            requiredFiles: [
                "\(variantFolder)/\(ModelNames.CohereTranscribe.encoderCompiledFile)",
                "\(variantFolder)/\(ModelNames.CohereTranscribe.decoderCacheExternalV3CompiledFile)",
                ModelNames.CohereTranscribe.vocab,
            ]
        )
    }

    package func encoderDirectory(in directory: URL) -> URL {
        directory.appending(path: variantFolder)
    }

    package func decoderDirectory(in directory: URL) -> URL {
        directory.appending(path: variantFolder)
    }

    package func vocabDirectory(in directory: URL) -> URL {
        directory
    }
}
