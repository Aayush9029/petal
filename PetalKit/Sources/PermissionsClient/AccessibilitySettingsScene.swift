import CoreGraphics

/// What System Settings shows at this moment, read from the window list.
struct AccessibilitySettingsScene: Equatable {
    /// The frame of the main window and all that is open on top of it, in AppKit coordinates.
    var frame: CGRect
    var visibleFrame: CGRect
    /// The heights of the sheets and dialogs on top of the main window, from back to front.
    var sheetHeights: [CGFloat] = []
    var showsMenu = false
    var showsFilePanel = false
}
