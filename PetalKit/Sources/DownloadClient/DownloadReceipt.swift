import Foundation

/// aria2 creates the folder and preallocates the weights before the transfer finishes, so a finished download records its file sizes.
struct DownloadReceipt: Sendable {
    let fileName: String
    let modelName: String
    let requiredFiles: Set<String>

    func includes(_ path: String) -> Bool {
        requiredFiles.coversPath(path)
    }

    func record(at directory: URL) throws {
        guard let files = inventory(of: directory) else {
            throw DownloadClientFailure.failed("\(modelName) download is incomplete.")
        }
        try JSONEncoder().encode(files).write(to: directory.appending(path: fileName), options: .atomic)
    }

    func matches(_ directory: URL) -> Bool {
        guard let data = try? Data(contentsOf: directory.appending(path: fileName)),
              let receipt = try? JSONDecoder().decode([String: Int].self, from: data)
        else { return false }
        return receipt == inventory(of: directory)
    }

    private func inventory(of directory: URL) -> [String: Int]? {
        guard let paths = FileManager.default.enumerator(atPath: directory.path) else { return nil }
        var files: [String: Int] = [:]
        for case let path as String in paths {
            guard includes(path.hasSuffix(".aria2") ? String(path.dropLast(6)) : path) else { continue }
            let url = directory.appending(path: path)
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]) else { return nil }
            guard values.isRegularFile == true else { continue }
            guard let size = values.fileSize, size > 0, url.pathExtension != "aria2" else { return nil }
            files[path] = size
        }
        let isComplete = requiredFiles.allSatisfy { name in files.keys.contains(where: Set([name]).coversPath) }
        return isComplete ? files : nil
    }
}

extension Set<String> {
    /// A name can be a folder, such as a compiled CoreML model.
    func coversPath(_ path: String) -> Bool {
        contains { path == $0 || path.hasPrefix($0 + "/") }
    }
}
