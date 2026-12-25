import Foundation
import Shared

nonisolated struct LoadedHistoryEntry: Equatable, Sendable {
    let entry: TranscriptHistoryEntry
    let contents: HistoryEntryContents
    private let searchText: ContiguousArray<CChar>

    init(day: String, entry: TranscriptHistoryEntry, contents: HistoryEntryContents) {
        self.entry = entry
        self.contents = contents
        searchText = Self.searchable([
            contents.transcript,
            contents.cleanup ?? "",
            entry.app?.app.name ?? "",
            entry.app?.website ?? "",
            entry.modelID,
            entry.modeSummary,
            day,
        ]
        .joined(separator: " "))
    }

    /// Comparing bytes keeps a search over thousands of transcripts inside one frame.
    static func searchable(_ text: String) -> ContiguousArray<CChar> {
        text.lowercased().precomposedStringWithCanonicalMapping.utf8CString
    }

    func matches(_ search: ContiguousArray<CChar>) -> Bool {
        searchText.withUnsafeBufferPointer { text in
            search.withUnsafeBufferPointer { strstr(text.baseAddress!, $0.baseAddress!) != nil }
        }
    }
}
