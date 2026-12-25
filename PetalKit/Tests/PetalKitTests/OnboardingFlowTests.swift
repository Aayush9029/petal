import ConcurrencyExtras
import Dependencies
import DependenciesTestSupport
import DownloadClient
import Foundation
import Onboarding
import PermissionsClient
import Shared
import Testing

@MainActor
@Suite(.dependencies)
struct OnboardingFlowTests {
    @Test
    func `Onboarding gates permissions and model download and completes from the ready page`() async {
        let microphone = LockIsolated(MicrophonePermissionState.notDetermined)
        let accessibility = LockIsolated(false)
        let permissionsModel = makeModel(page: .permissions) {
            $0.permissionsClient.microphonePermissionState = { microphone.value }
            $0.permissionsClient.requestMicrophonePermission = {
                microphone.setValue(.authorized)
                return true
            }
            $0.permissionsClient.hasAccessibilityPermission = { accessibility.value }
            $0.permissionsClient.requestAccessibilityPermission = {
                accessibility.setValue(true)
                return true
            }
        }
        #expect(permissionsModel.primaryDisabled)
        await permissionsModel.microphonePermissionButtonTapped()
        #expect(permissionsModel.primaryDisabled)
        await permissionsModel.accessibilityPermissionButtonTapped()
        #expect(!permissionsModel.primaryDisabled)

        let modelPage = makeModel(page: .model) { _ in }
        modelPage.selectedModelID = ModelOption.parakeetTDTCTC110M.rawValue
        modelPage.modelDownloadViewModel.state = .notDownloaded
        #expect(modelPage.primaryDisabled)
        modelPage.modelDownloadViewModel.state = .downloaded
        #expect(!modelPage.primaryDisabled)

        let ready = makeModel(page: .ready) { _ in }
        var completions = 0
        ready.onCompleted = { completions += 1 }
        #expect(ready.pageOrder.last == .ready)
        await ready.primaryActionTapped()
        #expect(completions == 1)
    }

    private func makeModel(page: OnboardingModel.Page, _ configure: (inout DependencyValues) -> Void) -> OnboardingModel {
        withDependencies {
            $0.date.now = Date(timeIntervalSince1970: 0)
            $0.downloadClient.modelDirectoryURL = { _ in FileManager.default.temporaryDirectory }
            configure(&$0)
        } operation: {
            OnboardingModel(initialPage: page)
        }
    }
}
