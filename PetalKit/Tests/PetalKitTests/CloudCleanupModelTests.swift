import CustomDump
import DebugSnapshots
import DependenciesTestSupport
import Foundation
import Shared
import Testing
@testable import CloudCleanupClient
@testable import CloudCleanupFeature
@testable import KeychainClient
import PermissionsClient

@MainActor
@Suite(.dependencies {
    $0.keychainClient = .inMemory()
    $0.cloudCleanupClient.verifyKey = { _ in }
    $0.cloudCleanupClient.availableModels = { _ in [CloudModel(id: "gpt-6-luna"), CloudModel(id: "gpt-5.5")] }
    $0.cloudCleanupClient.checkModel = { _ in }
})
struct CloudCleanupModelTests {
    @Dependency(\.keychainClient) var keychainClient

    @Test
    func `verifying saves a trimmed key, rejects bad keys without saving, and resets state on edit`() async {
        await withDependencies {
            $0.cloudCleanupClient.verifyKey = { _ in
                throw CloudCleanupError.http(status: 401, message: "Incorrect API key provided.")
            }
        } operation: {
            let rejected = CloudCleanupModel()
            rejected.apiKey = "sk-proj-wrong"
            await rejected.verifyButtonTapped()
            expectNoDifference(rejected.verification, .failed("Incorrect API key provided. (HTTP 401)"))
            #expect(keychainClient.string(CloudProvider.openAI.keychainAccount) == nil)
        }

        let model = CloudCleanupModel()
        model.apiKey = "  sk-proj-live  "
        await expect(model) {
            await model.verifyButtonTapped()
        } changes: {
            $0.verification = .verified
            $0.savedKeys[.openAI] = "sk-proj-live"
            $0.modelLists[.openAI] = .loaded([CloudModel(id: "gpt-6-luna"), CloudModel(id: "gpt-5.5")])
        }
        #expect(keychainClient.string(CloudProvider.openAI.keychainAccount) == "sk-proj-live")
        expectNoDifference(model.configuration, CloudCleanupConfiguration(
            connection: CloudConnection(provider: .openAI, apiKey: "sk-proj-live"),
            model: "gpt-6-luna",
            systemPrompt: CloudPromptPreset.cleanUp.prompt
        ))

        model.apiKey = "sk-proj-new"
        expectNoDifference(model.verification, .idle)
        model.verification = .verified
        model.modelSelected("gpt-6.1-sol")
        expectNoDifference(model.verification, .idle)
        model.verification = .verified
        model.serverURLInput = "http://localhost:1234/v1"
        expectNoDifference(model.verification, .idle)
    }

    @Test(.dependencies {
        $0.cloudCleanupClient.checkModel = { _ in
            throw CloudCleanupError.http(status: 404, message: "The model `gpt-9` does not exist.")
        }
    })
    func `a working key with a missing model is saved and reports the model`() async {
        let model = CloudCleanupModel()
        model.modelSelected("gpt-9")
        model.apiKey = "sk-proj-live"

        await expect(model) {
            await model.verifyButtonTapped()
        } changes: {
            $0.verification = .failed("The key works, but gpt-9 did not answer. The model `gpt-9` does not exist. (HTTP 404)")
            $0.savedKeys[.openAI] = "sk-proj-live"
            $0.modelLists[.openAI] = .loaded([CloudModel(id: "gpt-6-luna"), CloudModel(id: "gpt-5.5")])
        }
    }

    @Test(.dependencies {
        $0.cloudCleanupClient.verifyKey = { _ in
            Issue.record("Sent a request for another provider's key")
        }
    }, arguments: [
        (CloudProvider.openAI, "sk-ant-api03-abc", "This is an Anthropic key. Choose Anthropic above, or paste an OpenAI key."),
        (.anthropic, "sk-or-v1-abc", "This is an OpenRouter key. Choose OpenRouter above, or paste an Anthropic key."),
        (.openRouter, "sk-proj-abc", "This is an OpenAI key. Choose OpenAI above, or paste an OpenRouter key."),
        (.openAI, "sk-tr-v1-abc", "This is a TrustedRouter key. Choose TrustedRouter above, or paste an OpenAI key."),
        (.trustedRouter, "sk-or-v1-abc", "This is an OpenRouter key. Choose OpenRouter above, or paste a TrustedRouter key."),
    ])
    func `a key for another provider fails before any request`(provider: CloudProvider, key: String, message: String) async {
        let model = CloudCleanupModel()
        model.providerTapped(provider)
        model.apiKey = key

        await expect(model) {
            await model.verifyButtonTapped()
        } changes: {
            $0.verification = .failed(message)
        }
    }

    @Test
    func `switching providers during model discovery cannot check the next provider with the previous key`() async {
        let model = CloudCleanupModel()
        model.apiKey = "sk-test"
        await withDependencies {
            $0.cloudCleanupClient.availableModels = { _ in
                await model.providerTapped(.anthropic)
                return []
            }
            $0.cloudCleanupClient.checkModel = { _ in
                Issue.record("Checked a model after switching providers")
            }
        } operation: {
            await model.verifyButtonTapped()
        }

        #expect(model.provider == .anthropic)
        #expect(model.verification == .idle)
        #expect(model.configuration == nil)
    }

    @Test
    func `removing a custom server key discards the models loading with that key`() async throws {
        try keychainClient.setString("test", CloudProvider.custom.keychainAccount)
        let model = CloudCleanupModel()
        model.task()
        model.providerTapped(.custom)
        model.serverURLInput = "http://localhost:11434/v1"
        await withDependencies {
            $0.cloudCleanupClient.availableModels = { connection in
                #expect(connection.apiKey == "test")
                await model.removeKeyButtonTapped()
                return [CloudModel(id: "private-model")]
            }
        } operation: {
            await model.modelPickerOpened()
        }

        #expect(!model.hasSavedKey)
        #expect(model.modelList == .idle)
    }

    @Test(.dependencies {
        $0.keychainClient = .inMemory([CloudProvider.anthropic.keychainAccount: "sk-ant-saved"])
    })
    func `switching providers loads each provider's keychain key and removing deletes it`() {
        let model = CloudCleanupModel()
        model.task()
        model.apiKey = "sk-proj-typed"

        expect(model) {
            model.providerTapped(.anthropic)
        } changes: {
            $0.provider = .anthropic
            $0.apiKey = "sk-ant-saved"
        }
        #expect(model.modelID == "claude-opus-5-5")
        #expect(model.isConfigured)

        expect(model) {
            model.removeKeyButtonTapped()
        } changes: {
            $0.apiKey = ""
            $0.savedKeys[.anthropic] = nil
        }
        #expect(keychainClient.string(CloudProvider.anthropic.keychainAccount) == nil)
    }

    @Test(.dependencies {
        $0.cloudCleanupClient.availableModels = { _ in [CloudModel(id: "llama3.2"), CloudModel(id: "qwen3:8b")] }
    })
    func `verifying a custom server lists its models and picks the first`() async {
        let model = CloudCleanupModel()
        model.providerTapped(.custom)
        model.serverURLInput = "http://localhost:11434/v1"

        await expect(model) {
            await model.verifyButtonTapped()
        } changes: {
            $0.verification = .verified
            $0.modelLists[.custom] = .loaded([CloudModel(id: "llama3.2"), CloudModel(id: "qwen3:8b")])
        }
        #expect(model.modelID == "llama3.2")
        #expect(model.isConfigured)
        expectNoDifference(model.configuration?.connection, CloudConnection(provider: .custom, baseURL: "http://localhost:11434/v1"))
    }

    @Test
    func `model picker explains missing key, caches loaded models, and filters search with custom IDs`() async throws {
        let unauthenticated = CloudCleanupModel()
        await unauthenticated.modelPickerOpened()
        expectNoDifference(unauthenticated.modelList, .failed("Verify your API key to see every model."))

        let loads = LockIsolated(0)
        await withDependencies {
            $0.cloudCleanupClient.availableModels = { _ in
                loads.withValue { $0 += 1 }
                return [CloudModel(id: "openai/gpt-6-luna", name: "OpenAI: GPT-6 Luna"), CloudModel(id: "mistralai/mistral-small-2603", name: "Mistral: Small")]
            }
        } operation: {
            let model = CloudCleanupModel()
            model.providerTapped(.openRouter)
            await model.modelPickerOpened()
            await model.modelPickerOpened()
            #expect(loads.value == 1)

            expectNoDifference(model.models(matching: "mistral"), CloudModelSearchResults(
                all: [CloudModel(id: "mistralai/mistral-small-2603", name: "Mistral: Small")],
                customID: "mistral"
            ))
            expectNoDifference(model.models(matching: "openai/gpt-6-luna").customID, nil)

            model.modelSelected("my-org/fine-tune")
            #expect(model.selectedModel == CloudModel(id: "my-org/fine-tune"))
        }
    }

    @Test(.dependencies {
        $0.cloudCleanupClient.availableModels = { _ in [CloudModel(id: "z-ai/glm-5.3", name: "Z.ai: GLM 5.3")] }
    })
    func `the public TrustedRouter model list loads before a key is saved`() async {
        let model = CloudCleanupModel()
        model.providerTapped(.trustedRouter)
        await model.modelPickerOpened()
        expectNoDifference(model.modelList, .loaded([CloudModel(id: "z-ai/glm-5.3", name: "Z.ai: GLM 5.3")]))
    }

    @Test
    func `tools follow provider availability and Screen requests and polls permission only while enabled`() async {
        let checks = LockIsolated(0)
        let model = withDependencies {
            $0.continuousClock = ImmediateClock()
            $0.permissionsClient.hasScreenRecordingPermission = {
                checks.withValue { $0 += 1 }
                return checks.value >= 3
            }
            $0.permissionsClient.requestScreenRecordingPermission = { false }
        } operation: {
            CloudCleanupModel()
        }

        await model.screenRecordingPermissionTask()
        #expect(checks.value == 0)

        for tool in CloudTool.allCases {
            model.toolToggled(tool, isOn: true)
        }
        #expect(model.tools == [.dateTime, .webSearch, .clipboard, .selectedText, .screen])
        #expect(model.isToolMissingPermission(.screen))

        await model.screenRecordingPermissionTask()
        #expect(checks.value == 3)
        #expect(!model.isToolMissingPermission(.screen))

        model.providerTapped(.custom)
        #expect(model.tools == [.dateTime, .clipboard, .selectedText])
        #expect(!model.isToolAvailable(.webSearch))
        #expect(!model.isToolAvailable(.screen))
    }
}
