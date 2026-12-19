import AppKit
import CoreGraphics
import Foundation

enum AccessibilitySettingsWindowLocator {
    static let systemSettingsBundleIdentifier = "com.apple.systempreferences"

    private static let menuLayer = Int(CGWindowLevelForKey(.popUpMenuWindow))
    private static let filePanelLayer = Int(CGWindowLevelForKey(.modalPanelWindow))
    private static let minimumWindowSize = CGSize(width: 200, height: 200)

    static var isSystemSettingsFrontmost: Bool {
        NSWorkspace.shared.frontmostApplication?.bundleIdentifier == systemSettingsBundleIdentifier
    }

    /// The scene while System Settings is the front app and shows its window. The window list
    /// gives the frame, the layer, and the owner of each window with no Screen Recording permission.
    static func scene() -> AccessibilitySettingsScene? {
        guard let settings = NSWorkspace.shared.frontmostApplication,
              settings.bundleIdentifier == systemSettingsBundleIdentifier else {
            return nil
        }
        guard let windowInfo = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            .zero
        ) as? [[String: Any]] else {
            return fallbackScene()
        }

        var settingsFrames: [CGRect] = []
        var filePanelFrames: [CGRect] = []
        var menuFrames: [CGRect] = []
        for info in windowInfo {
            guard let layer = info[kCGWindowLayer as String] as? Int,
                  let bounds = info[kCGWindowBounds as String] as? [String: CGFloat] else {
                continue
            }
            let frame = CGRect(
                x: bounds["X"] ?? 0,
                y: bounds["Y"] ?? 0,
                width: bounds["Width"] ?? 0,
                height: bounds["Height"] ?? 0
            )
            let isSettingsWindow = info[kCGWindowOwnerPID as String] as? pid_t == settings.processIdentifier
            let isLarge = frame.width > minimumWindowSize.width && frame.height > minimumWindowSize.height

            if layer == menuLayer {
                // The Privacy & Security extension process owns the menu of the + button.
                menuFrames.append(frame)
            } else if isSettingsWindow, isLarge, layer == filePanelLayer {
                filePanelFrames.append(frame)
            } else if isSettingsWindow, isLarge, layer == 0 {
                settingsFrames.append(frame)
            }
        }

        // The window list goes from front to back, so the main window is the last one.
        guard let mainFrame = settingsFrames.last else { return nil }
        let unionFrame = (settingsFrames + filePanelFrames).reduce(mainFrame) { $0.union($1) }
        let geometry = appKitGeometry(from: unionFrame)
        return AccessibilitySettingsScene(
            frame: geometry.frame,
            visibleFrame: geometry.visibleFrame,
            sheetHeights: settingsFrames.dropLast().reversed().map(\.height),
            showsMenu: menuFrames.contains { $0.intersects(mainFrame) },
            showsFilePanel: !filePanelFrames.isEmpty
        )
    }

    private static func fallbackScene() -> AccessibilitySettingsScene {
        let visibleFrame = NSScreen.main?.visibleFrame
            ?? CGRect(x: 0, y: 0, width: 1_100, height: 800)
        return AccessibilitySettingsScene(
            frame: visibleFrame.insetBy(dx: 80, dy: 70),
            visibleFrame: visibleFrame
        )
    }

    private static func appKitGeometry(
        from coreGraphicsFrame: CGRect
    ) -> (frame: CGRect, visibleFrame: CGRect) {
        let screens = NSScreen.screens.compactMap { screen -> (
            frame: CGRect,
            visibleFrame: CGRect,
            coreGraphicsBounds: CGRect
        )? in
            guard let screenNumber = screen.deviceDescription[
                NSDeviceDescriptionKey("NSScreenNumber")
            ] as? NSNumber else {
                return nil
            }

            return (
                frame: screen.frame,
                visibleFrame: screen.visibleFrame,
                coreGraphicsBounds: CGDisplayBounds(CGDirectDisplayID(screenNumber.uint32Value))
            )
        }

        guard let matchedScreen = screens
            .filter({ $0.coreGraphicsBounds.intersects(coreGraphicsFrame) })
            .max(by: { lhs, rhs in
                intersectionArea(lhs.coreGraphicsBounds, coreGraphicsFrame)
                    < intersectionArea(rhs.coreGraphicsBounds, coreGraphicsFrame)
            }) else {
            let visibleFrame = NSScreen.main?.visibleFrame
                ?? CGRect(origin: .zero, size: coreGraphicsFrame.size)
            return (frame: coreGraphicsFrame, visibleFrame: visibleFrame)
        }

        let localX = coreGraphicsFrame.minX - matchedScreen.coreGraphicsBounds.minX
        let localY = coreGraphicsFrame.minY - matchedScreen.coreGraphicsBounds.minY
        return (
            frame: CGRect(
                x: matchedScreen.frame.minX + localX,
                y: matchedScreen.frame.maxY - localY - coreGraphicsFrame.height,
                width: coreGraphicsFrame.width,
                height: coreGraphicsFrame.height
            ),
            visibleFrame: matchedScreen.visibleFrame
        )
    }

    private static func intersectionArea(_ lhs: CGRect, _ rhs: CGRect) -> CGFloat {
        let intersection = lhs.intersection(rhs)
        return intersection.width * intersection.height
    }
}
