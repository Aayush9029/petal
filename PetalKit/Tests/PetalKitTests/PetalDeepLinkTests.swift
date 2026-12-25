import AppFeature
import Foundation
import Testing

@Test
func deepLinksParseAllPetalCommandsAndIgnoreUnknownURLs() throws {
    let valid: [(String, PetalDeepLinkCommand)] = [
        ("petal://start", .start),
        ("petal://stop", .stop),
        ("petal://toggle", .toggle),
        ("petal://setup", .setup),
        ("petal://settings", .settings),
        ("petal://check-for-updates", .checkForUpdates),
        ("PETAL:///CHECK_FOR_UPDATES", .checkForUpdates),
    ]
    for (url, command) in valid {
        #expect(PetalDeepLinkCommand.parse(try #require(URL(string: url))) == command)
    }
    for invalid in ["https://start", "petal://unknown"] {
        #expect(PetalDeepLinkCommand.parse(try #require(URL(string: invalid))) == nil)
    }
}
