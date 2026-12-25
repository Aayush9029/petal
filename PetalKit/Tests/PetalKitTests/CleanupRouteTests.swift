import Foundation
import Shared
import Testing

@Test
func websiteDomainParsingKeepsValidHostsAndRejectsInvalidInput() {
    for (input, domain) in [
        ("github.com", "github.com"),
        ("https://www.GitHub.com/apple/swift", "github.com"),
        ("  mail.google.com/mail/u/0  ", "mail.google.com"),
        ("localhost:3000", "localhost"),
    ] {
        #expect(CleanupRoute.domain(from: input) == domain)
    }
    for invalid in ["", "   ", "github", "https://"] {
        #expect(CleanupRoute.domain(from: invalid) == nil)
    }
}

@Test
func aWebsiteRouteWinsOverItsBrowserRoute() {
    let browser = CleanupRoute(id: CleanupRoute.ID(UUID()), trigger: .app(.safari), prompt: "Browser")
    let github = CleanupRoute(id: CleanupRoute.ID(UUID()), trigger: .website("github.com"), prompt: "GitHub")
    let routes = [browser, github]

    #expect(routes.route(for: FocusedApp(app: .safari, website: "gist.github.com"))?.prompt == "GitHub")
    #expect(routes.route(for: FocusedApp(app: .safari, website: "github.com"))?.prompt == "GitHub")
    #expect(routes.route(for: FocusedApp(app: .safari, website: "notgithub.com"))?.prompt == "Browser")
    #expect(routes.route(for: FocusedApp(app: .safari))?.prompt == "Browser")
    #expect(routes.route(for: FocusedApp(app: .mail)) == nil)
    #expect(routes.route(for: nil) == nil)
}

@Test
func historyEntriesKeepTranscriptAndCleanupApartAndDecodeWithOrWithoutApp() throws {
    let cleaned = TranscriptHistoryEntry(
        id: UUID(), timestamp: .now, modelID: "m", audioDurationSeconds: 1,
        variants: [
            TranscriptHistoryVariant(mode: "verbatim", transcriptionElapsedSeconds: 1, characterCount: 5, pasteResult: "pasted", transcriptRelativePath: "clean.txt"),
            TranscriptHistoryVariant(mode: "original", transcriptionElapsedSeconds: 1, characterCount: 9, pasteResult: "skipped", transcriptRelativePath: "raw.txt"),
        ]
    )
    #expect(cleaned.transcriptVariant?.transcriptRelativePath == "raw.txt")
    #expect(cleaned.cleanupVariant?.transcriptRelativePath == "clean.txt")

    let plain = TranscriptHistoryEntry(
        id: UUID(), timestamp: .now, modelID: "m", audioDurationSeconds: 1,
        app: FocusedApp(app: .safari, website: "github.com"),
        variants: [TranscriptHistoryVariant(mode: "verbatim", transcriptionElapsedSeconds: 1, characterCount: 5, pasteResult: "pasted", transcriptRelativePath: "raw.txt")]
    )
    #expect(plain.transcriptVariant?.transcriptRelativePath == "raw.txt")
    #expect(plain.cleanupVariant == nil)

    let decoded = try JSONDecoder().decode(TranscriptHistoryEntry.self, from: JSONEncoder().encode(plain))
    #expect(decoded.app == FocusedApp(app: .safari, website: "github.com"))

    let legacy = #"{"id":"\#(UUID().uuidString)","timestamp":0,"modelID":"m","variants":[]}"#
    #expect(try JSONDecoder().decode(TranscriptHistoryEntry.self, from: Data(legacy.utf8)).app == nil)
}

@Test
func cleanupRoutesPreserveEngineAndDecodeOlderAndNewerVersions() throws {
    let older = """
    {"id":"\(UUID().uuidString)","trigger":{"website":{"_0":"github.com"}},"action":"cleanUp","prompt":"Hi"}
    """
    #expect(try JSONDecoder().decode(CleanupRoute.self, from: Data(older.utf8)).cleanupModel == nil)

    let newer = """
    {"id":"\(UUID().uuidString)","trigger":{"website":{"_0":"github.com"}},"action":"cleanUp","prompt":"Hi","cleanupModel":"petal-w2"}
    """
    let decodedNewer = try JSONDecoder().decode(CleanupRoute.self, from: Data(newer.utf8))
    #expect(decodedNewer.prompt == "Hi")
    #expect(decodedNewer.cleanupModel == nil)

    let route = CleanupRoute(id: CleanupRoute.ID(UUID()), trigger: .app(.mail), prompt: "Hi", cleanupModel: .cloud)
    #expect(try JSONDecoder().decode(CleanupRoute.self, from: JSONEncoder().encode(route)) == route)
}
