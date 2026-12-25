import ApplicationsClient
import CustomDump
import DependenciesTestSupport
import Foundation
import Shared
import Testing
@testable import CloudCleanupClient
@testable import CloudCleanupFeature
@testable import KeychainClient
@testable import RouterFeature

@MainActor
@Suite(.dependencies {
    $0.keychainClient = .inMemory()
    $0.uuid = .incrementing
    $0.applicationsClient.runningApplications = {
        AsyncStream { continuation in
            continuation.yield([.mail, .slack, .terminal])
            continuation.finish()
        }
    }
    $0.applicationsClient.chooseApplication = { .notes }
})
struct RouterModelTests {
    @Test
    func `adding app and website routes normalizes domains, deduplicates apps, filters search, and falls back on removal`() async throws {
        let model = RouterModel(cloud: CloudCleanupModel())
        await model.task()

        model.runningAppTapped(.mail)
        let mailRoute = try #require(model.routes.first)
        expectNoDifference(mailRoute.trigger, .app(.mail))
        #expect(model.selectedStyle == .preset(.email))
        #expect(model.addableRunningApps == [.slack, .terminal])

        model.fallbackTapped()
        model.runningAppTapped(.mail)
        #expect(model.routes.count == 1)
        #expect(model.selection == .route(mailRoute.id))

        model.chooseApplicationButtonTapped()
        expectNoDifference(model.selectedRoute?.trigger, .app(.notes))

        model.addRouteButtonTapped()
        model.addRouteQuery = "https://www.GitHub.com/apple/swift"
        #expect(model.addRouteWebsite == "github.com")
        model.addRouteSubmitted()
        #expect(model.destination == nil)
        expectNoDifference(model.selectedRoute?.trigger, .website("github.com"))

        model.addRouteButtonTapped()
        model.addRouteQuery = "term"
        #expect(model.addRouteApps == [.terminal])
        model.addRouteSubmitted()
        expectNoDifference(model.selectedRoute?.trigger, .app(.terminal))

        model.addRouteButtonTapped()
        model.addRouteQuery = "not-a-domain-or-unique-match"
        let countBefore = model.routes.count
        model.addRouteSubmitted()
        #expect(model.routes.count == countBefore)
        #expect(model.destination == .addRoute)

        model.removeRouteButtonTapped(model.routes.last!.id)
        #expect(model.selection == .fallback)
    }

    @Test
    func `fallback and route prompts stay isolated across cloud and Apple Intelligence, preserve prompt on As Said, and restore missing transcript tag`() {
        let model = RouterModel(cloud: CloudCleanupModel())
        model.$cleanupModel.withLock { $0 = .appleIntelligence }
        #expect(model.selectedStyle == .preset(.cleanUp))

        model.presetTapped(.email)
        #expect(model.smartPrompt == CloudPromptPreset.email.prompt)
        #expect(model.cloudSystemPrompt == CloudPromptPreset.cleanUp.prompt)
        model.presetTapped(.cleanUp)
        #expect(model.smartPrompt == TranscriptionMode.defaultSmartPrompt)

        model.$cleanupModel.withLock { $0 = .cloud }
        model.presetTapped(.notes)
        #expect(model.cloudSystemPrompt == CloudPromptPreset.notes.prompt)
        #expect(model.smartPrompt == TranscriptionMode.defaultSmartPrompt)

        model.runningAppTapped(.terminal)
        model.pasteAsSaidTapped()
        #expect(model.selectedStyle == .pasteAsSaid)
        #expect(model.selectedRoute?.prompt == CloudPromptPreset.aiPrompt.prompt)
        #expect(!model.canRunTest)

        model.presetTapped(.notes)
        model.selectedPrompt = "Fix my words.  \n"
        #expect(model.selectedStyle == .custom)
        #expect(model.isTranscriptTagMissing)
        model.addTranscriptTagButtonTapped()
        #expect(model.selectedRoute?.prompt == "Fix my words.\n\n\(CloudPromptTranscript.sentence)")
        #expect(!model.isTranscriptTagMissing)

        model.resetPromptButtonTapped()
        #expect(model.selectedRoute?.prompt == CloudPromptPreset.notes.prompt)
        #expect(!model.canResetPrompt)
    }

    @Test
    func `a route can override the default cleanup engine while fallback and As Said routes cannot`() {
        let model = RouterModel(cloud: CloudCleanupModel())
        model.$cleanupModel.withLock { $0 = .petalW1 }
        model.fallbackTapped()
        #expect(!model.canPickCleanupModel)
        model.selectedCleanupModel = .cloud
        #expect(model.effectiveCleanupModel == .petalW1)

        model.runningAppTapped(.slack)
        #expect(model.canPickCleanupModel)
        model.selectedCleanupModel = .cloud
        #expect(model.effectiveCleanupModel == .cloud)
        #expect(model.routeCleanupModels == [.cloud])

        model.pasteAsSaidTapped()
        #expect(model.routeCleanupModels.isEmpty)
        model.presetTapped(.cleanUp)
        model.selectedCleanupModel = nil
        #expect(model.effectiveCleanupModel == .petalW1)
    }

    @Test(.dependencies {
        $0.continuousClock = ImmediateClock()
        $0.keychainClient = .inMemory([CloudProvider.openAI.keychainAccount: "sk-proj-live"])
        $0.cloudCleanupClient.clean = { transcript, configuration in
            CloudCleanupResult(text: "\(configuration.systemPrompt.prefix(9)): \(transcript)", model: configuration.model, elapsed: .milliseconds(900))
        }
        $0.foundationModelClient.refine = { transcript, prompt in "\(prompt == TranscriptionMode.defaultSmartPrompt): \(transcript)" }
    })
    func `test runs use the route's engine and prompt, and Apple Intelligence uses its tuned prompt`() async {
        let model = RouterModel(cloud: CloudCleanupModel())
        model.$cleanupModel.withLock { $0 = .petalW1 }
        model.runningAppTapped(.slack)
        #expect(!model.canRunTest)

        model.selectedCleanupModel = .cloud
        model.selectedPrompt = "Be brief."
        model.sampleTranscript = "um hi"
        await model.runTestButtonTapped()
        expectNoDifference(model.testRun, .finished(CloudCleanupResult(text: "Be brief.: um hi", model: "gpt-6-luna", elapsed: .milliseconds(900))))

        model.fallbackTapped()
        model.$cleanupModel.withLock { $0 = .appleIntelligence }
        model.sampleTranscript = "um hi"
        await model.runTestButtonTapped()
        expectNoDifference(model.testRun, .finished(CloudCleanupResult(text: "true: um hi")))
    }

    @Test
    func `test runs report missing API keys and provider errors`() async {
        let missingKey = RouterModel(cloud: CloudCleanupModel())
        missingKey.$cleanupModel.withLock { $0 = .cloud }
        await missingKey.runTestButtonTapped()
        expectNoDifference(missingKey.testRun, .failed("Verify an API key first."))

        await withDependencies {
            $0.keychainClient = .inMemory([CloudProvider.openAI.keychainAccount: "sk-proj-live"])
            $0.cloudCleanupClient.clean = { _, _ in throw CloudCleanupError.emptyResponse }
        } operation: {
            let failing = RouterModel(cloud: CloudCleanupModel())
            failing.$cleanupModel.withLock { $0 = .cloud }
            await failing.runTestButtonTapped()
            expectNoDifference(failing.testRun, .failed("The model returned no text."))
        }
    }
}

extension MacApp {
    static let mail = MacApp(bundleID: "com.apple.mail", name: "Mail")
    static let slack = MacApp(bundleID: "com.tinyspeck.slackmacgap", name: "Slack")
    static let terminal = MacApp(bundleID: "com.apple.Terminal", name: "Terminal")
    static let notes = MacApp(bundleID: "com.apple.Notes", name: "Notes")
    static let safari = MacApp(bundleID: "com.apple.Safari", name: "Safari")
}
