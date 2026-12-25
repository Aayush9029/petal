import Dependencies
import DependenciesMacros
import Foundation
import os
import Shared

@DependencyClient
public struct LogClient: Sendable {
    public var debug: @Sendable (_ category: String, _ message: String) -> Void = { _, _ in }
    public var info: @Sendable (_ category: String, _ message: String) -> Void = { _, _ in }
    public var error: @Sendable (_ category: String, _ message: String) -> Void = { _, _ in }
    public var logFileURL: @Sendable () -> URL? = { nil }
}

extension LogClient: DependencyKey {
    public static var liveValue: Self {
        let fileWriter = LogFileWriter()

        @Sendable func log(_ level: OSLogType, _ name: String, _ category: String, _ message: String) {
            Logger(subsystem: "com.optimalapps.petal", category: category).log(level: level, "\(message, privacy: .public)")
            fileWriter.write(level: name, category: category, message: message)
        }

        return Self(
            debug: { log(.debug, "DEBUG", $0, $1) },
            info: { log(.info, "INFO", $0, $1) },
            error: { log(.error, "ERROR", $0, $1) },
            logFileURL: {
                fileWriter.currentFileURLIfExists()
            }
        )
    }
}

extension LogClient: TestDependencyKey {
    public static var testValue: Self {
        Self()
    }
}

public extension DependencyValues {
    var logClient: LogClient {
        get { self[LogClient.self] }
        set { self[LogClient.self] = newValue }
    }
}

private final class LogFileWriter: @unchecked Sendable {
    @SharedReader(.logsEnabled) private var logsEnabled
    private static let logsDirectory = PetalPaths.documents.appending(path: "logs", directoryHint: .isDirectory)

    private let queue = DispatchQueue(label: "com.optimalapps.petal.log-file-writer", qos: .utility)
    private var fileHandle: FileHandle?
    let currentFileURL: URL

    init() {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        let fileName = "petal-\(formatter.string(from: Date())).log"
        let url = Self.logsDirectory.appendingPathComponent(fileName)

        self.currentFileURL = url
    }

    func currentFileURLIfExists() -> URL? {
        let url = currentFileURL
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return url
    }

    func write(level: String, category: String, message: String) {
        guard logsEnabled else { return }

        let timestamp = Date.now.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
        let line = "[\(timestamp)] [\(level)] [\(category)] \(message)\n"

        guard let data = line.data(using: .utf8) else { return }
        queue.async {
            let fm = FileManager.default
            try? fm.createDirectory(at: Self.logsDirectory, withIntermediateDirectories: true)
            if !fm.fileExists(atPath: self.currentFileURL.path) {
                _ = fm.createFile(atPath: self.currentFileURL.path, contents: nil)
                self.fileHandle = nil
            }
            if self.fileHandle == nil {
                self.fileHandle = try? FileHandle(forWritingTo: self.currentFileURL)
                _ = try? self.fileHandle?.seekToEnd()
            }
            self.fileHandle?.write(data)
        }
    }
}
