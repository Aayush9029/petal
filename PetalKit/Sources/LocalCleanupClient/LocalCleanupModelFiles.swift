import DownloadClient
import Foundation
import VoxtralCore

enum LocalCleanupModelFiles {
    static let sizeLabel = "1.0 GB"

    private static let repository = HubRepository("Aayush9029/petal-w1-4bit")
    private static let legacyRepository = HubRepository("Aayush9029/petal-w1")
    private static let retiredRepository = HubRepository("Aayush9029/s1-mini-mlx-8bit")
    private static let revision = "v1.4"
    private static let revisionFile = ".petal-revision"

    static var directory: URL? { repository.installedDirectory(where: isComplete) }
    static var retiredDirectory: URL? { retiredRepository.existingDirectory }

    static var isOutdated: Bool {
        guard let directory else { return legacyRepository.existingDirectory != nil }
        return !isCurrent(at: directory)
    }

    static func install(progress: @escaping DownloadProgressCallback) async throws {
        if let directory, !isCurrent(at: directory) {
            let manager = FileManager.default
            let staging = try manager.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: directory, create: true)
            defer { try? manager.removeItem(at: staging) }
            let replacement = staging.appending(path: "weights")
            try await download(to: replacement, progress: progress)
            _ = try manager.replaceItemAt(directory, withItemAt: replacement)
        } else if directory == nil {
            try await download(to: repository.localDirectory, progress: progress)
        }
        if let legacy = legacyRepository.existingDirectory { try? FileManager.default.removeItem(at: legacy) }
    }

    static func delete() throws {
        for directory in [directory, legacyRepository.existingDirectory].compactMap(\.self) {
            try FileManager.default.removeItem(at: directory)
        }
    }

    private static func isCurrent(at directory: URL) -> Bool {
        let recorded = try? String(contentsOf: directory.appending(path: revisionFile), encoding: .utf8)
        return recorded?.trimmingCharacters(in: .whitespacesAndNewlines) == revision
    }

    private static func isComplete(at directory: URL) -> Bool {
        ModelWeights.hasContents(directory.appending(path: "tokenizer.json"))
            && ModelWeights.hasContents(directory.appending(path: "tokenizer_config.json"))
            && ModelWeights.areComplete(at: directory)
    }

    private static func download(to directory: URL, progress: @escaping DownloadProgressCallback) async throws {
        try await ModelDownloader.downloadFromHuggingFace(
            repoId: repository.id, subfolder: nil, destination: directory,
            fileFilter: ModelWeights.isModelFile, progress: progress
        )
        guard isComplete(at: directory) else { throw LocalCleanupError.incompleteDownload }
        try revision.write(to: directory.appending(path: revisionFile), atomically: true, encoding: .utf8)
    }
}
