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
    func `Onboarding stays on the permissions page until both permissions are allowed`() async {
        let microphone = LockIsolated(MicrophonePermissionState.notDetermined)
        let accessibility = LockIsolated(false)
        let model = makeModel(page: .permissions) {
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
        #expect(model.primaryDisabled)

        await model.microphonePermissionButtonTapped()
        #expect(model.primaryDisabled)

        await model.accessibilityPermissionButtonTapped()
        #expect(!model.primaryDisabled)
    }

    @Test
    func `Onboarding stays on the model page until the selected model is downloaded`() {
        let model = makeModel(page: .model) { _ in }
        model.selectedModelID = ModelOption.parakeetTDTCTC110M.rawValue
        model.modelDownloadViewModel.state = .notDownloaded
        #expect(model.primaryDisabled)

        model.modelDownloadViewModel.state = .downloaded
        #expect(!model.primaryDisabled)
    }

    @Test
    func `Setup completes from the ready page, the last page of the flow`() async {
        let model = makeModel(page: .ready) { _ in }
        var completions = 0
        model.onCompleted = { completions += 1 }

        #expect(model.pageOrder.last == .ready)
        await model.primaryActionTapped()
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
