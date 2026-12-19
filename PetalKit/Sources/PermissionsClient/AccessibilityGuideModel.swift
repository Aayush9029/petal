import Observation

@MainActor
@Observable
final class AccessibilityGuideModel {
    let steps: [AccessibilityGuideStep]
    private(set) var activeStep: AccessibilityGuideStep
    /// System Settings shows a file panel when the + button has no list of recent requests.
    private(set) var choosesFromFilePanel = false

    @ObservationIgnored private let flow: AccessibilityGuideFlow

    init(flow: AccessibilityGuideFlow = .current) {
        self.flow = flow
        steps = flow.steps
        activeStep = flow.steps[0]
    }

    func sceneChanged(_ scene: AccessibilitySettingsScene) {
        activeStep = flow.activeStep(in: scene)
        if scene.showsMenu || scene.showsFilePanel {
            choosesFromFilePanel = scene.showsFilePanel
        }
    }
}
