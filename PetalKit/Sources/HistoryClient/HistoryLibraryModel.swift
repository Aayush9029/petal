import Combine
import Dependencies
import Foundation
import Observation
import Shared

@MainActor
@Observable
public final class HistoryLibraryModel {
    @ObservationIgnored @Dependency(\.historyClient) private var historyClient
    @ObservationIgnored @Shared(.historyRetentionMode) public var historyRetentionMode
    @ObservationIgnored @Shared(.transcriptHistoryDays) private var transcriptHistoryDays: [TranscriptHistoryDay]

    private var loadedHistory: [UUID: LoadedHistoryEntry] = [:]
    public private(set) var hasLoadedHistory = false
    /// The recordings that are picked in select mode, or nil outside of it.
    public private(set) var selection: Set<UUID>?
    private static let firstHistoryPageSize = 24

    public init() {}

    public var historyDirectoryDisplayPath: String {
        historyClient.historyDirectoryPath().replacingOccurrences(
            of: FileManager.default.homeDirectoryForCurrentUser.path,
            with: "~"
        )
    }

    private var historyDays: [TranscriptHistoryDay] {
        transcriptHistoryDays.sorted { $0.day > $1.day }
    }

    public func historyTask() async {
        // `Observations` needs macOS 26, so this follows the shared value through its publisher.
        for await _ in $transcriptHistoryDays.publisher.values {
            await loadHistory()
        }
    }

    public func historyDays(matching query: String) -> [TranscriptHistoryDay] {
        let search = LoadedHistoryEntry.searchable(query.trimmingCharacters(in: .whitespacesAndNewlines))
        let isShown = { (entry: TranscriptHistoryEntry) -> Bool in
            guard let loaded = self.loadedHistory[entry.id] else { return false }
            return loaded.matches(search)
        }
        return historyDays.compactMap { day in
            var filteredDay = day
            filteredDay.entries.removeAll { !isShown($0) }
            return filteredDay.entries.isEmpty ? nil : filteredDay
        }
    }

    /// Starts select mode with the first recording.
    public func toggleSelection(of entryID: UUID) {
        selection = (selection ?? []).symmetricDifference([entryID])
    }

    public func selectAll(matching query: String) {
        let shown = historyDays(matching: query).flatMap(\.entries.ids)
        guard !shown.isEmpty else { return }
        selection = Set(shown)
    }

    public func endSelection() {
        selection = nil
    }

    /// The text of the picked recordings, in the order of the list.
    public var selectedText: String {
        guard let selection, !selection.isEmpty else { return "" }
        return historyDays.lazy
            .flatMap(\.entries)
            .filter { selection.contains($0.id) }
            .map { self.contents(for: $0).preferredText }
            .filter { !$0.isEmpty }
            .joined(separator: "\n\n")
    }

    public func contents(for entry: TranscriptHistoryEntry) -> HistoryEntryContents {
        loadedHistory[entry.id]?.contents ?? HistoryEntryContents()
    }

    public func historyRetentionModeChanged(_ mode: HistoryRetentionMode) {
        $historyRetentionMode.withLock { $0 = mode }
        Task { [historyClient] in await historyClient.applyRetention() }
    }

    public func openHistoryInFinder() {
        historyClient.openHistoryFolder()
    }

    private func loadHistory() async {
        while !Task.isCancelled {
            var entryIDs = Set<UUID>()
            var stale: [(day: String, entry: TranscriptHistoryEntry)] = []
            for day in historyDays {
                for entry in day.entries {
                    entryIDs.insert(entry.id)
                    if loadedHistory[entry.id]?.entry != entry {
                        stale.append((day.day, entry))
                    }
                }
            }
            if loadedHistory.keys.contains(where: { !entryIDs.contains($0) }) {
                loadedHistory = loadedHistory.filter { entryIDs.contains($0.key) }
                selection?.formIntersection(entryIDs)
                if entryIDs.isEmpty { selection = nil }
            }
            guard !stale.isEmpty else { break }

            let batch = hasLoadedHistory ? stale : Array(stale.prefix(Self.firstHistoryPageSize))
            let loaded = await Self.loadHistoryEntries(batch, historyClient: historyClient)
            guard !Task.isCancelled else { return }
            loadedHistory.merge(loaded) { $1 }
            hasLoadedHistory = true
        }
        if !Task.isCancelled {
            hasLoadedHistory = true
        }
    }

    @concurrent
    nonisolated private static func loadHistoryEntries(
        _ requests: [(day: String, entry: TranscriptHistoryEntry)],
        historyClient: HistoryClient
    ) async -> [UUID: LoadedHistoryEntry] {
        let contents = await historyClient.entryContents(requests.map { $0.entry })
        var loaded: [UUID: LoadedHistoryEntry] = [:]
        loaded.reserveCapacity(requests.count)
        for request in requests {
            loaded[request.entry.id] = LoadedHistoryEntry(
                day: request.day,
                entry: request.entry,
                contents: contents[request.entry.id] ?? HistoryEntryContents()
            )
        }
        return loaded
    }

    public func deleteEntries(_ entryIDs: Set<UUID>) async {
        await historyClient.deleteEntries(entryIDs)
    }

    public func deleteAllHistory() async {
        await historyClient.deleteAll()
    }

    public func deleteMediaOnly() async {
        await historyClient.deleteMediaOnly()
    }
}
