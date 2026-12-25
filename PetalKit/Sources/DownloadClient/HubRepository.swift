import Foundation
import VoxtralCore

package struct HubRepository: Sendable {
    package let id: String

    package init(_ id: String) {
        self.id = id
    }

    package var localDirectory: URL { ModelDownloader.localPath(for: info) }

    /// The copy in the Hugging Face cache wins over the one in Petal's models folder.
    package var existingDirectory: URL? { ModelDownloader.findModelPath(for: info) }

    package func installedDirectory(where isComplete: (URL) -> Bool) -> URL? {
        if let existingDirectory, isComplete(existingDirectory) { return existingDirectory }
        return isComplete(localDirectory) ? localDirectory : nil
    }

    private var info: VoxtralModelInfo {
        VoxtralModelInfo(id: id, repoId: id, name: "", description: "", size: "", quantization: "", parameters: "")
    }
}
