import AppKit
import Dependencies
import DependenciesMacros
import Foundation
import OSLog
import Shared

@DependencyClient
public struct HistoryClient: Sendable {
    /// Returns `false` while the recording file is still the only copy.
    public var save: @Sendable (
        _ recording: HistoryRecording, _ texts: [HistoryText], _ replacing: TranscriptHistoryEntry?
    ) async -> Bool = { _, _, _ in false }
    public var deleteEntries: @Sendable (Set<UUID>) async -> Void
    public var deleteMediaOnly: @Sendable () async -> Void
    public var deleteAll: @Sendable () async -> Void
    /// Makes the saved files and the index match the retention setting.
    public var applyRetention: @Sendable () async -> Void
    public var openHistoryFolder: @Sendable () -> Void
    public var historyAudioURL: @Sendable (String?) -> URL? = { _ in nil }
    public var transcriptText: @Sendable (String?) -> String? = { _ in nil }
    public var entryContents: @Sendable ([TranscriptHistoryEntry]) async -> [UUID: HistoryEntryContents] = { _ in [:] }
    public var historyDirectoryPath: @Sendable () -> String = { "" }
}

public struct HistoryRecording: Sendable {
    public var id: UUID
    public var audioURL: URL
    public var modelID: String
    public var timestamp: Date
    public var duration: TimeInterval
    public var elapsed: TimeInterval
    public var app: FocusedApp?

    public init(
        id: UUID,
        audioURL: URL,
        modelID: String,
        timestamp: Date,
        duration: TimeInterval,
        elapsed: TimeInterval,
        app: FocusedApp?
    ) {
        self.id = id
        self.audioURL = audioURL
        self.modelID = modelID
        self.timestamp = timestamp
        self.duration = duration
        self.elapsed = elapsed
        self.app = app
    }
}

public struct HistoryText: Equatable, Sendable {
    public var mode: String
    public var text: String
    public var pasteResult: String

    public init(mode: String, text: String, pasteResult: String) {
        self.mode = mode
        self.text = text
        self.pasteResult = pasteResult
    }
}

extension HistoryClient: DependencyKey {
    public static var liveValue: Self {
        let runtime = HistoryRuntime()
        return Self(
            save: { await runtime.save($0, texts: $1, replacing: $2) },
            deleteEntries: { await runtime.deleteEntries($0) },
            deleteMediaOnly: { await runtime.deleteMediaOnly() },
            deleteAll: { await runtime.deleteAll() },
            applyRetention: { await runtime.applyRetention() },
            openHistoryFolder: { runtime.openHistoryFolder() },
            historyAudioURL: { runtime.existingArtifact(at: $0) },
            transcriptText: { runtime.transcriptText(relativePath: $0) },
            entryContents: { await runtime.entryContents($0) },
            historyDirectoryPath: { PetalPaths.history.path }
        )
    }
}

extension HistoryClient: TestDependencyKey {
    public static var testValue: Self {
        Self()
    }
}

public extension DependencyValues {
    var historyClient: HistoryClient {
        get { self[HistoryClient.self] }
        set { self[HistoryClient.self] = newValue }
    }
}

@globalActor
private actor HistoryIndex {
    static let shared = HistoryIndex()
}

private struct HistoryRuntime: Sendable {
    /// Sharing encodes and writes the whole file on the caller's thread after it releases its lock,
    /// so one actor off the main thread makes every change.
    private let days = Shared(.transcriptHistoryDays)
    private let retentionMode = SharedReader(.historyRetentionMode)
    private let compressesAudio = SharedReader(.compressHistoryAudio)

    func save(
        _ recording: HistoryRecording, texts: [HistoryText], replacing replaced: TranscriptHistoryEntry?
    ) async -> Bool {
        let retention = retentionMode.wrappedValue
        guard retention.keepsHistory else { return true }

        let entry = entry(for: recording, texts: texts, replacing: replaced, retention: retention)
        let newArtifacts = entry.artifactPaths.subtracting(replaced?.artifactPaths ?? [])
        do {
            ensureDataDirectories(retentionMode: retention)
            if replaced == nil, let audio = entry.audioRelativePath.flatMap(historyURL) {
                let profile: HistoryAudioCompressionProfile = compressesAudio.wrappedValue ? .aggressive : .standard
                try await profile.encode(from: recording.audioURL, to: audio)
                Self.applyProtection(to: audio)
            }
            for text in texts {
                guard let file = entry.variants[id: text.mode]?.transcriptRelativePath.flatMap(historyURL) else { continue }
                try text.text.write(to: file, atomically: true, encoding: .utf8)
                Self.applyProtection(to: file)
            }
        } catch {
            removeArtifacts(newArtifacts)
            Logger(subsystem: "com.optimalapps.petal", category: "HistoryClient")
                .error("Could not save history artifacts: \(error.localizedDescription, privacy: .public)")
            return false
        }

        let isCommitted = await commit(entry, replacing: replaced, retention: retention)
        if !isCommitted { removeArtifacts(newArtifacts) }
        return isCommitted || !retentionMode.wrappedValue.keepsHistory
    }

    private func entry(
        for recording: HistoryRecording,
        texts: [HistoryText],
        replacing replaced: TranscriptHistoryEntry?,
        retention: HistoryRetentionMode
    ) -> TranscriptHistoryEntry {
        func fileNameSafe(_ text: String) -> String { text.replacingOccurrences(of: "/", with: "-") }
        let stamp = Self.historyArtifactFormatter.string(from: recording.timestamp)
        let name = "\(stamp)-\(fileNameSafe(recording.modelID))-\(UUID().uuidString)"
        let audioPath: String? = if let replaced {
            replaced.audioRelativePath
        } else {
            retention.keepsAudio ? "media/\(name).m4a" : nil
        }
        return TranscriptHistoryEntry(
            id: recording.id,
            timestamp: recording.timestamp,
            modelID: recording.modelID,
            audioDurationSeconds: recording.duration,
            audioRelativePath: audioPath,
            app: recording.app,
            variants: IdentifiedArray(texts.map { text in
                TranscriptHistoryVariant(
                    mode: text.mode,
                    transcriptionElapsedSeconds: recording.elapsed,
                    characterCount: text.text.count,
                    pasteResult: text.pasteResult,
                    transcriptRelativePath: retention.keepsTranscripts ? "transcripts/\(name)-\(fileNameSafe(text.mode)).txt" : nil
                )
            }, uniquingIDsWith: { $1 })
        )
    }

    @HistoryIndex
    private func commit(
        _ entry: TranscriptHistoryEntry, replacing replaced: TranscriptHistoryEntry?, retention: HistoryRetentionMode
    ) -> Bool {
        guard retentionMode.wrappedValue == retention else { return false }
        return days.withLock { days in
            if let replaced {
                guard let index = days.firstIndex(where: { $0.entries[id: entry.id] == replaced }) else { return false }
                days[index].entries[id: entry.id] = entry
                removeArtifacts(replaced.artifactPaths.subtracting(entry.artifactPaths), unusedIn: days)
                return true
            }
            let day = Self.historyDayFormatter.string(from: entry.timestamp)
            let index = days.firstIndex { $0.day == day } ?? days.endIndex
            if index == days.endIndex { days.append(TranscriptHistoryDay(day: day)) }
            days[index].entries[id: entry.id] = entry
            days[index].entries.sort { $0.timestamp > $1.timestamp }
            days.sort { $0.day > $1.day }
            return true
        }
    }

    @HistoryIndex
    func deleteEntries(_ ids: Set<UUID>) {
        days.withLock { days in
            var artifacts: Set<String> = []
            for index in days.indices {
                for entry in days[index].entries where ids.contains(entry.id) {
                    artifacts.formUnion(entry.artifactPaths)
                }
                days[index].entries.removeAll { ids.contains($0.id) }
            }
            days.removeAll(where: \.entries.isEmpty)
            removeArtifacts(artifacts, unusedIn: days)
        }
    }

    @HistoryIndex
    func deleteMediaOnly() {
        try? FileManager.default.removeItem(at: Self.historyMediaDirectoryURL)
        days.withLock { days in
            for dayIndex in days.indices {
                for entryID in days[dayIndex].entries.ids {
                    days[dayIndex].entries[id: entryID]?.audioRelativePath = nil
                }
            }
        }
    }

    @HistoryIndex
    func deleteAll() {
        try? FileManager.default.removeItem(at: PetalPaths.history)
        guard !days.wrappedValue.isEmpty else { return }
        days.withLock { $0 = [] }
    }

    @concurrent
    func applyRetention() async {
        let retention = retentionMode.wrappedValue
        guard retention.keepsHistory else { return await deleteAll() }
        if !retention.keepsAudio {
            try? FileManager.default.removeItem(at: Self.historyMediaDirectoryURL)
        }
        if !retention.keepsTranscripts {
            try? FileManager.default.removeItem(at: Self.historyTranscriptsDirectoryURL)
        }
        ensureDataDirectories(retentionMode: retention)

        let current = days.wrappedValue
        let kept = reconciled(current, retentionMode: retention)
        guard kept != current else { return }
        if !(await replace(current, with: kept)) { await applyRetention() }
    }

    @HistoryIndex
    private func replace(_ current: [TranscriptHistoryDay], with kept: [TranscriptHistoryDay]) -> Bool {
        guard days.wrappedValue == current else { return false }
        days.withLock { $0 = kept }
        return true
    }

    func openHistoryFolder() {
        let retention = retentionMode.wrappedValue
        guard retention.keepsHistory else { return }
        if !FileManager.default.fileExists(atPath: PetalPaths.history.path) {
            ensureDataDirectories(retentionMode: retention)
        }
        NSWorkspace.shared.open(PetalPaths.history)
    }

    func transcriptText(relativePath: String?) -> String? {
        guard let transcriptURL = existingArtifact(at: relativePath) else { return nil }
        return try? String(contentsOf: transcriptURL, encoding: .utf8)
    }

    func entryContents(_ entries: [TranscriptHistoryEntry]) async -> [UUID: HistoryEntryContents] {
        let chunkSize = 64
        return await withTaskGroup(of: [(UUID, HistoryEntryContents)].self) { group in
            for start in stride(from: 0, to: entries.count, by: chunkSize) {
                let chunk = entries[start ..< min(start + chunkSize, entries.count)]
                group.addTask {
                    chunk.map { ($0.id, self.contents(of: $0)) }
                }
            }
            var contents: [UUID: HistoryEntryContents] = [:]
            contents.reserveCapacity(entries.count)
            for await pairs in group {
                for (id, entryContents) in pairs {
                    contents[id] = entryContents
                }
            }
            return contents
        }
    }

    private func contents(of entry: TranscriptHistoryEntry) -> HistoryEntryContents {
        HistoryEntryContents(
            transcript: transcriptText(relativePath: entry.transcriptVariant?.transcriptRelativePath) ?? "",
            cleanup: entry.cleanupVariant.flatMap { transcriptText(relativePath: $0.transcriptRelativePath) },
            audioURL: existingArtifact(at: entry.audioRelativePath)
        )
    }

    private func removeArtifacts(_ paths: Set<String>, unusedIn remainingDays: [TranscriptHistoryDay] = []) {
        guard !paths.isEmpty else { return }
        let used = remainingDays.lazy.flatMap(\.entries).reduce(into: Set<String>()) { $0.formUnion($1.artifactPaths) }
        for url in paths.subtracting(used).compactMap(historyURL) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    private func ensureDataDirectories(retentionMode: HistoryRetentionMode) {
        let fileManager = FileManager.default
        Self.ensureDirectory(PetalPaths.history, using: fileManager)
        if retentionMode.keepsAudio {
            Self.ensureDirectory(Self.historyMediaDirectoryURL, using: fileManager)
        }
        if retentionMode.keepsTranscripts {
            Self.ensureDirectory(Self.historyTranscriptsDirectoryURL, using: fileManager)
        }
    }

    private func reconciled(
        _ days: [TranscriptHistoryDay],
        retentionMode: HistoryRetentionMode
    ) -> [TranscriptHistoryDay] {
        days.compactMap { day in
            let entries = day.entries.compactMap { entry -> TranscriptHistoryEntry? in
                var entry = entry
                if !retentionMode.keepsAudio || existingArtifact(at: entry.audioRelativePath) == nil {
                    entry.audioRelativePath = nil
                }
                entry.variants = IdentifiedArray(uniqueElements: entry.variants.compactMap { variant in
                    if retentionMode.keepsTranscripts, existingArtifact(at: variant.transcriptRelativePath) != nil {
                        return variant
                    }
                    guard !retentionMode.keepsTranscripts || entry.audioRelativePath != nil else { return nil }
                    var variant = variant
                    variant.transcriptRelativePath = nil
                    return variant
                })
                return entry.variants.isEmpty ? nil : entry
            }
            guard !entries.isEmpty else { return nil }
            return TranscriptHistoryDay(day: day.day, entries: IdentifiedArray(uniqueElements: entries.sorted { $0.timestamp > $1.timestamp }))
        }
        .sorted { $0.day > $1.day }
    }

    func existingArtifact(at relativePath: String?) -> URL? {
        guard let relativePath, let url = historyURL(relativePath),
              FileManager.default.fileExists(atPath: url.path) else { return nil }
        return url
    }

    private func historyURL(_ relativePath: String) -> URL? {
        let candidate = PetalPaths.history.appending(path: relativePath).standardizedFileURL
        let base = PetalPaths.history.standardizedFileURL
        guard candidate.path.hasPrefix(base.path + "/") else { return nil }
        return candidate
    }

    private static let historyDayFormatter = formatter("yyyy-MM-dd")
    private static let historyArtifactFormatter = formatter("yyyyMMdd-HHmmss")

    private static func formatter(_ format: String) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = format
        return formatter
    }

    private static var protectedAttributes: [FileAttributeKey: Any] {
        [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
    }

    private static func ensureDirectory(_ url: URL, using fileManager: FileManager) {
        try? fileManager.createDirectory(at: url, withIntermediateDirectories: true, attributes: protectedAttributes)
        applyProtection(to: url, using: fileManager)
    }

    private static func applyProtection(to url: URL, using fileManager: FileManager = FileManager.default) {
        try? fileManager.setAttributes(protectedAttributes, ofItemAtPath: url.path)
    }

    private static var historyMediaDirectoryURL: URL {
        PetalPaths.history.appending(path: "media", directoryHint: .isDirectory)
    }

    private static var historyTranscriptsDirectoryURL: URL {
        PetalPaths.history.appending(path: "transcripts", directoryHint: .isDirectory)
    }
}

private extension TranscriptHistoryEntry {
    var artifactPaths: Set<String> {
        var paths = Set(variants.compactMap(\.transcriptRelativePath))
        if let audioRelativePath { paths.insert(audioRelativePath) }
        return paths
    }
}
