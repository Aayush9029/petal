import CoreGraphics
import Foundation

/// The steps that System Settings needs for the grant. macOS 27.3 replaced the Accessibility
/// list and its switches with "System & App Protection Override", where the + button adds an app.
enum AccessibilityGuideFlow: Sendable {
    case protectionOverride
    case switchList

    static var current: Self {
        let version = OperatingSystemVersion(majorVersion: 27, minorVersion: 3, patchVersion: 0)
        return ProcessInfo.processInfo.isOperatingSystemAtLeast(version) ? .protectionOverride : .switchList
    }

    var steps: [AccessibilityGuideStep] {
        switch self {
        case .protectionOverride:
            [.clickAdd, .chooseApp, .overrideProtections, .acknowledgeWarnings, .authenticate]
        case .switchList:
            [.turnOnSwitch, .confirmIdentity]
        }
    }

    /// The "Choose Apps" sheet is 338 points high and the warning sheet is 557 points or more.
    private static let warningSheetMinHeight: CGFloat = 450

    func activeStep(in scene: AccessibilitySettingsScene) -> AccessibilityGuideStep {
        switch self {
        case .protectionOverride:
            guard let sheetHeight = scene.sheetHeights.first else {
                return scene.showsMenu || scene.showsFilePanel ? .chooseApp : .clickAdd
            }
            guard scene.sheetHeights.count == 1 else { return .authenticate }
            return sheetHeight < Self.warningSheetMinHeight ? .overrideProtections : .acknowledgeWarnings
        case .switchList:
            return scene.sheetHeights.isEmpty ? .turnOnSwitch : .confirmIdentity
        }
    }
}
