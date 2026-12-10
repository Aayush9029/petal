import Dependencies
import Foundation
import IdentifiedCollections
import Observation
import Sharing
import Shared

@MainActor
@Observable
public final class DictionaryModel {
    @ObservationIgnored @Shared(.transcriptDictionary) public var entries: IdentifiedArrayOf<DictionaryEntry>
    public var searchText = ""
    /// The entry whose word field takes keyboard focus, for example a new entry.
    public var focusedEntryID: DictionaryEntry.ID?

    @ObservationIgnored @Dependency(\.uuid) private var uuid

    public init() {}

    public var visibleEntries: [DictionaryEntry] {
        entries.filter { $0.matches(searchText) }
    }

    public func addButtonTapped() {
        searchText = ""
        if let blank = entries.first(where: { !$0.isValid && $0.aliases.isEmpty }) {
            focusedEntryID = blank.id
            return
        }
        let entry = DictionaryEntry(id: DictionaryEntry.ID(uuid()))
        $entries.withLock { _ = $0.insert(entry, at: 0) }
        focusedEntryID = entry.id
    }

    public func wordChanged(_ id: DictionaryEntry.ID, to word: String) {
        $entries.withLock { $0[id: id]?.word = word }
    }

    public func soundsLikeChanged(_ id: DictionaryEntry.ID, to soundsLike: String) {
        $entries.withLock { $0[id: id]?.soundsLike = soundsLike }
    }

    public func deleteButtonTapped(_ id: DictionaryEntry.ID) {
        $entries.withLock { _ = $0.remove(id: id) }
        if focusedEntryID == id { focusedEntryID = nil }
    }

    /// An entry with no word does nothing, so it goes when the user leaves the pane.
    public func onDisappear() {
        focusedEntryID = nil
        $entries.withLock { $0.removeAll { !$0.isValid } }
    }
}
