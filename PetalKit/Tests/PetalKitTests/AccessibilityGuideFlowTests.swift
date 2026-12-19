import CoreGraphics
import CustomDump
import Testing
@testable import PermissionsClient

@Suite("Accessibility guide flow")
struct AccessibilityGuideFlowTests {
    private func scene(
        sheetHeights: [CGFloat] = [],
        showsMenu: Bool = false,
        showsFilePanel: Bool = false
    ) -> AccessibilitySettingsScene {
        AccessibilitySettingsScene(
            frame: CGRect(x: 270, y: 110, width: 740, height: 625),
            visibleFrame: CGRect(x: 0, y: 0, width: 1_280, height: 770),
            sheetHeights: sheetHeights,
            showsMenu: showsMenu,
            showsFilePanel: showsFilePanel
        )
    }

    @Test
    func `On macOS 27.3, the active step follows the windows that System Settings showed in the test VM`() {
        let flow = AccessibilityGuideFlow.protectionOverride
        expectNoDifference(flow.activeStep(in: scene()), .clickAdd)
        expectNoDifference(flow.activeStep(in: scene(showsMenu: true)), .chooseApp)
        expectNoDifference(flow.activeStep(in: scene(showsFilePanel: true)), .chooseApp)
        expectNoDifference(flow.activeStep(in: scene(sheetHeights: [338])), .overrideProtections)
        expectNoDifference(flow.activeStep(in: scene(sheetHeights: [557])), .acknowledgeWarnings)
        expectNoDifference(flow.activeStep(in: scene(sheetHeights: [600, 385])), .authenticate)
    }

    @Test
    func `Before macOS 27.3, a dialog on top of the Accessibility list is the authentication step`() {
        let flow = AccessibilityGuideFlow.switchList
        expectNoDifference(flow.activeStep(in: scene()), .turnOnSwitch)
        expectNoDifference(flow.activeStep(in: scene(sheetHeights: [385])), .confirmIdentity)
    }
}
