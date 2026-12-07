import FluidAudio
import Foundation
import VoxtralCore

/// Downloads only the INT8 encoder, FP16 v3 static-shape decoder, and vocabulary from FluidInference's CoreML repo.
package struct CohereModelArtifacts: Sendable {
    package static let q8 = CohereModelArtifacts()

    private let variantFolder = "q8"
    private let receiptName = ".petal-cohere-q8-v3.json"

    package var requiredFiles: Set<String> {
        [
            "\(variantFolder)/\(ModelNames.CohereTranscribe.encoderCompiledFile)",
            "\(variantFolder)/\(ModelNames.CohereTranscribe.decoderCacheExternalV3CompiledFile)",
            ModelNames.CohereTranscribe.vocab,
        ]
    }

    var directory: URL {
        ModelDownloader.modelsDirectory
            .appending(path: "FluidInference--cohere-transcribe-03-2026-coreml")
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

    func includes(_ path: String) -> Bool {
        requiredFiles.contains { path == $0 || path.hasPrefix($0 + "/") }
    }

    // aria2 creates the directory and preallocates weights before the transfer finishes.
    package func recordCompletedDownload(at directory: URL) throws {
        let files = try inventory(at: directory)
        try JSONEncoder().encode(files).write(to: directory.appendingPathComponent(receiptName), options: .atomic)
    }

    package func isDownloaded(at directory: URL) -> Bool {
        guard !ModelWeights.hasIncompleteTransfer(at: directory),
              let data = try? Data(contentsOf: directory.appendingPathComponent(receiptName)),
              let receipt = try? JSONDecoder().decode([String: Int].self, from: data),
              let files = try? inventory(at: directory)
        else { return false }
        return receipt == files
    }

    private func inventory(at directory: URL) throws -> [String: Int] {
        let manager = FileManager.default
        guard requiredFiles.allSatisfy({ manager.fileExists(atPath: directory.appendingPathComponent($0).path) }),
              let enumerator = manager.enumerator(atPath: directory.path)
        else { throw DownloadClientFailure.failed("Cohere Transcribe download is incomplete.") }

        var files: [String: Int] = [:]
        for case let path as String in enumerator {
            guard includes(path) else { continue }
            let url = directory.appendingPathComponent(path)
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard values.isRegularFile == true else { continue }
            guard let size = values.fileSize, size > 0, url.pathExtension != "aria2" else {
                throw DownloadClientFailure.failed("Cohere Transcribe download is incomplete.")
            }
            files[path] = size
        }
        guard requiredFiles.allSatisfy({ name in files.keys.contains { $0 == name || $0.hasPrefix(name + "/") } }) else {
            throw DownloadClientFailure.failed("Cohere Transcribe download is incomplete.")
        }
        return files
    }
}
