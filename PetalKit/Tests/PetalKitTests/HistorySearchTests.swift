import DependenciesTestSupport
import Foundation
import Shared
import Testing
@testable import HistoryClient

@MainActor
@Suite(.dependencies, .timeLimit(.minutes(1)))
struct HistorySearchTests {
    @Test
    func `search finds a transcript in any case and in either Unicode form, and by the app it went to`() async {
        let entry = TranscriptHistoryEntry(
            id: UUID(0), timestamp: Date(timeIntervalSince1970: 0), modelID: "model", audioDurationSeconds: 1,
            app: FocusedApp(app: MacApp(bundleID: "com.apple.mail", name: "Mail")),
            variants: [TranscriptHistoryVariant(mode: "verbatim", transcriptionElapsedSeconds: 1, characterCount: 1, pasteResult: "pasted")]
        )
        @Shared(.transcriptHistoryDays) var days
        $days.withLock { $0 = [TranscriptHistoryDay(day: "1970-01-01", entries: [entry])] }
        let model = withDependencies {
            $0.historyClient.entryContents = { _ in [entry.id: HistoryEntryContents(transcript: "Meet at the CAF\u{C9}")] }
        } operation: {
            HistoryLibraryModel()
        }
        let loading = Task { await model.historyTask() }
        defer { loading.cancel() }
        while !model.hasLoadedHistory, !Task.isCancelled { await Task.yield() }

        for query in ["", "meet at", "cafe\u{301}", "  MAIL "] {
            #expect(model.historyDays(matching: query).map(\.day) == ["1970-01-01"], "\(query)")
        }
        #expect(model.historyDays(matching: "coffee").isEmpty)
    }

    @Test
    func `select all picks the recordings of the search, copies them in list order and lets go of deleted ones`() async throws {
        let entries = (0 ..< 3).map { index in
            TranscriptHistoryEntry(
                id: UUID(index), timestamp: Date(timeIntervalSince1970: Double(-index)), modelID: "model", audioDurationSeconds: 1, variants: []
            )
        }
        @Shared(.transcriptHistoryDays) var days
        $days.withLock {
            $0 = [
                TranscriptHistoryDay(day: "1969-12-30", entries: [entries[2]]),
                TranscriptHistoryDay(day: "1970-01-01", entries: [entries[0], entries[1]]),
            ]
        }
        let model = withDependencies {
            $0.historyClient.entryContents = { _ in
                [
                    entries[0].id: HistoryEntryContents(transcript: "um ship it", cleanup: "Ship it."),
                    entries[1].id: HistoryEntryContents(transcript: "call Sam"),
                    entries[2].id: HistoryEntryContents(transcript: "ship the notes"),
                ]
            }
        } operation: {
            HistoryLibraryModel()
        }
        let loading = Task { await model.historyTask() }
        defer { loading.cancel() }
        while !model.hasLoadedHistory, !Task.isCancelled { await Task.yield() }

        model.selectAll(matching: "ship")
        #expect(model.selection == [entries[0].id, entries[2].id])
        #expect(model.selectedText == "Ship it.\n\nship the notes")

        model.toggleSelection(of: entries[1].id)
        $days.withLock { $0.removeFirst() }
        while model.selection?.contains(entries[2].id) == true, !Task.isCancelled { await Task.yield() }
        #expect(model.selection == [entries[0].id, entries[1].id])

        $days.withLock { $0 = [] }
        while model.selection != nil, !Task.isCancelled { await Task.yield() }
        #expect(model.selection == nil)
    }
}
