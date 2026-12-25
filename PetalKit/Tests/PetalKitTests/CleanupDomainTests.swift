import AppFeature
@testable import CloudCleanupFeature
import Dependencies
import Foundation
import FoundationModelClient
@testable import KeychainClient
@testable import LocalCleanupClient
@testable import Shared
import Testing

@Test
func petalW1PromptMatchesQwen3NonThinkingLayout() {
    let text = LocalCleanupPrompt.text(transcript: "um hi")
    #expect(text.hasPrefix("<|im_start|>system\n\(LocalCleanupPrompt.petalW1System)<|im_end|>"))
    #expect(text.hasSuffix("<|im_start|>user\num hi<|im_end|>\n<|im_start|>assistant\n<think>\n\n</think>\n\n"))
}

@Test(arguments: [
    ("OK", CleanupMinimumWords.three, false),
    ("wow", .two, false),
    ("sounds good", .three, false),
    ("send it to sam", .three, true),
    ("OK", .any, true),
    ("um", .five, true),
    ("send the report to sam today please", .ten, false),
    ("please send the quarterly report to sam before the meeting today", .ten, true),
    ("明天下午三点开会", .three, true),
])
func shortDictationsSkipCleanup(transcript: String, minimum: CleanupMinimumWords, allowsCleanup: Bool) {
    #expect(minimum.allowsCleanup(of: transcript) == allowsCleanup)
}

@Test
func wordCountAndFillerOnlyDetectionIgnorePunctuation() {
    #expect(CleanupMinimumWords.wordCount("  Wait — what?!  ") == 2)
    #expect(CleanupMinimumWords.wordCount("") == 0)
    #expect(FillerWords.isFillerOnly("um"))
    #expect(FillerWords.isFillerOnly("Uh, hmm... um."))
    #expect(!FillerWords.isFillerOnly("um yes"))
    #expect(!FillerWords.isFillerOnly(""))
}

@Test
func retiredS1MiniSettingsAreRemovedAndSelectionMovesToPetalW1() {
    #expect(CleanupModel(rawValue: "s1-mini") == .petalW1)

    let suite = UUID().uuidString
    let store = UserDefaults(suiteName: suite)!
    defer { store.removePersistentDomain(forName: suite) }
    store.set("formal", forKey: "s1_mini_styling")
    store.set("Prompt", forKey: "s1_mini_system_prompt")
    store.set("cloud", forKey: "cleanup_model")
    withDependencies {
        $0.defaultAppStorage = store
    } operation: {
        CleanupModel.removeRetiredSettings()
    }
    #expect(store.string(forKey: "s1_mini_styling") == nil)
    #expect(store.string(forKey: "s1_mini_system_prompt") == nil)
    #expect(store.string(forKey: "cleanup_model") == "cloud")
}

@Test(arguments: [
    (appleIntelligence: true, mode: "smart", expected: CleanupModel.appleIntelligence),
    (appleIntelligence: true, mode: "verbatim", expected: .off),
    (appleIntelligence: false, mode: "smart", expected: .off),
])
@MainActor
func legacyAppleIntelligenceSettingMigrates(appleIntelligence: Bool, mode: String, expected: CleanupModel) {
    let suite = UUID().uuidString
    let store = UserDefaults(suiteName: suite)!
    defer { store.removePersistentDomain(forName: suite) }
    store.set(appleIntelligence, forKey: "apple_intelligence_enabled")
    store.set(mode, forKey: "transcription_mode")
    withDependencies {
        $0.defaultAppStorage = store
    } operation: {
        let model = AppModel()
        #expect(SettingsViewModel(appModel: model).cleanupModel == expected)
    }
}

@Test
@MainActor
func clickingTheRouterTurnsCleanupOffAndBackOnWithTheSameModel() async {
    let settings = withDependencies {
        $0.defaultAppStorage = UserDefaults(suiteName: UUID().uuidString)!
        $0.foundationModelClient.isAvailable = { true }
        $0.keychainClient = .inMemory([CloudProvider.anthropic.keychainAccount: "sk-ant-saved"])
        $0.localCleanupClient.isDownloaded = { false }
        $0.localCleanupClient.unload = {}
    } operation: {
        @Shared(.cleanupModel) var cleanupModel
        @Shared(.cloudProvider) var provider
        $cleanupModel.withLock { $0 = .off }
        $provider.withLock { $0 = .anthropic }
        return SettingsViewModel(appModel: AppModel())
    }
    settings.cloudCleanup.task()

    await settings.routerTapped()
    #expect(settings.cleanupModel == .appleIntelligence, "Without a model to go back to, a local one comes before the cloud.")

    await settings.cleanupModelTapped(.cloud)
    await settings.routerTapped()
    #expect(settings.cleanupModel == .off)
    await settings.routerTapped()
    #expect(settings.cleanupModel == .cloud)
}

private func wordCount(_ text: String) -> Int { text.split(whereSeparator: \.isWhitespace).count }

@Test
func chunkerSplitsBySentenceOrWordJoinsByLayoutAndGuardsEmptyOutput() {
    #expect(CleanupChunker(maxTokens: 10).chunks("  one two three  ", tokenCount: wordCount) == ["one two three"])
    #expect(CleanupChunker(maxTokens: 10).chunks("   ", tokenCount: wordCount).isEmpty)

    let sentences = "One two three four. Five six seven eight. Nine ten eleven twelve."
    #expect(CleanupChunker(maxTokens: 8).chunks(sentences, tokenCount: wordCount) == [
        "One two three four. Five six seven eight.",
        "Nine ten eleven twelve.",
    ])

    let words = (1 ... 25).map { "w\($0)" }
    let wordChunks = CleanupChunker(maxTokens: 10).chunks(words.joined(separator: " "), tokenCount: wordCount)
    #expect(wordChunks.count == 3)
    #expect(wordChunks.allSatisfy { wordCount($0) <= 10 })
    #expect(wordChunks.joined(separator: " ") == words.joined(separator: " "))

    #expect(CleanupChunker.join(["First.", "", "Second."]) == "First. Second.")
    #expect(CleanupChunker.join(["Hi Sam,\n\nBody.", "Thanks,\nJo"]) == "Hi Sam,\n\nBody.\n\nThanks,\nJo")

    #expect(CleanupChunker.canBeFillerOnly("um uh"))
    #expect(!CleanupChunker.canBeFillerOnly(String(repeating: "word ", count: 20)))
}
