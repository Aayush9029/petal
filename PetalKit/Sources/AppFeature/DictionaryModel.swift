import Dependencies
import Foundation
import IdentifiedCollections
import Observation
import Sharing
import Shared

@MainActor
@Observable
public final class DictionaryModel {
    public enum Field: Hashable, Sendable {
        case draftHeard
        case draftWord
        case heard(DictionaryEntry.ID)
        case word(DictionaryEntry.ID)
    }

    public enum DraftHint: Equatable, Sendable {
        case tab
        case add(enabled: Bool)
    }

    @ObservationIgnored @Shared(.transcriptDictionary) public var entries: IdentifiedArrayOf<DictionaryEntry>
    public var searchText = ""
    public var draftHeard = ""
    public var draftWord = ""
    public var focus: Field?

    @ObservationIgnored @Dependency(\.uuid) private var uuid

    public init() {}

    public var visibleEntries: [DictionaryEntry] {
        entries.filter { $0.matches(searchText) }
    }

    public var canAddDraft: Bool {
        !draftHeard.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !draftWord.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public var draftHint: DraftHint {
        if !canAddDraft, focus == .draftHeard { return .tab }
        return .add(enabled: canAddDraft)
    }

    public func onAppear() {
        if focus == nil { focus = .draftHeard }
    }

    public var focusedEntryID: DictionaryEntry.ID? {
        switch focus {
        case let .heard(id), let .word(id): id
        case .draftHeard, .draftWord, nil: nil
        }
    }

    /// The draft button and ⌘↩ both come here. From a saved row, ⌘↩ goes back to the draft.
    /// Until the draft is complete, it moves focus to the empty field.
    public func addButtonTapped() {
        if focusedEntryID != nil {
            focus = .draftHeard
            return
        }
        guard canAddDraft else {
            focus = draftHeard.trimmingCharacters(in: .whitespaces).isEmpty ? .draftHeard : .draftWord
            return
        }
        let entry = DictionaryEntry(
            id: DictionaryEntry.ID(uuid()),
            word: draftWord.trimmingCharacters(in: .whitespacesAndNewlines),
            soundsLike: draftHeard.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        $entries.withLock { _ = $0.insert(entry, at: 0) }
        draftHeard = ""
        draftWord = ""
        searchText = ""
        focus = .draftHeard
    }

    public func wordChanged(_ id: DictionaryEntry.ID, to word: String) {
        $entries.withLock { $0[id: id]?.word = word }
    }

    public func soundsLikeChanged(_ id: DictionaryEntry.ID, to soundsLike: String) {
        $entries.withLock { $0[id: id]?.soundsLike = soundsLike }
    }

    /// Focus moves to the next visible row, so ⌘⌫ can delete one row after another.
    public func deleteButtonTapped(_ id: DictionaryEntry.ID) {
        let wasFocused = focusedEntryID == id
        let visible = visibleEntries
        let next = visible.firstIndex { $0.id == id }.flatMap { index in
            visible.indices.contains(index + 1) ? visible[index + 1] : (index > 0 ? visible[index - 1] : nil)
        }
        $entries.withLock { _ = $0.remove(id: id) }
        if wasFocused { focus = next.map { .heard($0.id) } ?? .draftHeard }
    }

    /// An entry whose word the user erased does nothing, so it goes when the user leaves the pane.
    public func onDisappear() {
        focus = nil
        $entries.withLock { $0.removeAll { !$0.isValid } }
    }
}
