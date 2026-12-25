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
}
