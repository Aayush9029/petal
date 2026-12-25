import AppKit
import SwiftUI

@MainActor
final class PopupPanelController: NSObject, NSWindowDelegate {
    static let contentWidth: CGFloat = 312

    private static let menuBarGap: CGFloat = 6
    private static let screenEdgeInset: CGFloat = 8
    // AppKit delivers the status-item click after resign-key dismisses the panel.
    private static let reopenSuppression: TimeInterval = 0.25

    private let panel: PopupPanel
    private let hostingController: NSHostingController<AnyView>
    private let onDismiss: () -> Void
    private var globalMonitor: Any?
    private var dismissedAt: Date = .distantPast
    private var anchorFrame: NSRect = .zero

    var isVisible: Bool { panel.isVisible }

    var wasJustDismissed: Bool {
        Date().timeIntervalSince(dismissedAt) < Self.reopenSuppression
    }

    init<Content: View>(content: Content, onDismiss: @escaping () -> Void) {
        self.onDismiss = onDismiss
        self.hostingController = NSHostingController(rootView: AnyView(content))
        panel = PopupPanel(
            contentRect: NSRect(x: 0, y: 0, width: Self.contentWidth, height: 400),
            styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
            backing: .buffered,
            defer: true
        )
        super.init()

        hostingController.sizingOptions = [.preferredContentSize]
        panel.contentViewController = hostingController
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.level = .popUpMenu
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.animationBehavior = .utilityWindow
        panel.delegate = self
        panel.onCancel = { [weak self] in self?.dismiss() }
    }

    func windowDidResignKey(_ notification: Notification) {
        clickedOutside()
    }

    func windowDidResize(_ notification: Notification) {
        pinTopEdge()
    }

    func show(below anchor: NSRect) {
        anchorFrame = anchor
        panel.setContentSize(hostingController.view.fittingSize)
        pinTopEdge()
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        panel.makeKey()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.12
            panel.animator().alphaValue = 1
        }
        installGlobalMonitor()
    }

    func dismiss() {
        guard panel.isVisible else { return }
        dismissedAt = Date()
        removeGlobalMonitor()
        panel.orderOut(nil)
        onDismiss()
    }

    /// A click in Finder can start the drag of an audio file, so the menu stays open for the drop.
    private func clickedOutside() {
        guard !Self.isPointerOverFinder else { return }
        dismiss()
    }

    private static var isPointerOverFinder: Bool {
        let window = NSWindow.windowNumber(at: NSEvent.mouseLocation, belowWindowWithWindowNumber: 0)
        let info = CGWindowListCopyWindowInfo(.optionIncludingWindow, CGWindowID(window)) as? [[String: Any]]
        guard let owner = info?.first?[kCGWindowOwnerPID as String] as? pid_t else { return false }
        return NSRunningApplication(processIdentifier: owner)?.bundleIdentifier == "com.apple.finder"
    }

    // AppKit anchors resizing at the bottom left. Keep the top edge below the menu bar.
    private func pinTopEdge() {
        guard anchorFrame != .zero else { return }
        let size = panel.frame.size
        var origin = NSPoint(
            x: anchorFrame.midX - size.width / 2,
            y: anchorFrame.minY - size.height - Self.menuBarGap
        )
        if let screen = NSScreen.screens.first(where: { $0.frame.intersects(anchorFrame) }) ?? NSScreen.main {
            let visible = screen.visibleFrame
            origin.x = min(max(origin.x, visible.minX + Self.screenEdgeInset), visible.maxX - size.width - Self.screenEdgeInset)
            origin.y = max(origin.y, visible.minY + Self.screenEdgeInset)
        }
        panel.setFrameOrigin(origin)
    }

    private func installGlobalMonitor() {
        guard globalMonitor == nil else { return }
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            MainActor.assumeIsolated { self?.clickedOutside() }
        }
    }

    private func removeGlobalMonitor() {
        guard let globalMonitor else { return }
        NSEvent.removeMonitor(globalMonitor)
        self.globalMonitor = nil
    }
}
