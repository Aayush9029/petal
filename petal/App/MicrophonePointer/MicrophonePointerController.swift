import AppKit
import SwiftUI

@MainActor
final class MicrophonePointerController {
    private static let visibleSeconds = 12.0
    private static let screenEdgeInset: CGFloat = 8

    private let onClick: () -> Void
    private var panel: NSPanel?
    private var hideTask: Task<Void, Never>?

    init(onClick: @escaping () -> Void) {
        self.onClick = onClick
    }

    func show(below anchor: NSRect) {
        hide()
        // Without a screen, the menu bar has no room for the icon, so there is nothing to point at.
        guard let screen = NSScreen.screens.first(where: { $0.frame.intersects(anchor) }) else { return }
        let size = MicrophonePointerView.size
        let limits = screen.visibleFrame.insetBy(dx: Self.screenEdgeInset, dy: 0)
        let x = min(max(anchor.midX - size.width / 2, limits.minX), limits.maxX - size.width)
        let frame = NSRect(x: x, y: anchor.minY - size.height - 2, width: size.width, height: size.height)

        let panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.contentView = NSHostingView(rootView: MicrophonePointerView(tipX: anchor.midX - x) { [weak self] in
            self?.hide()
            self?.onClick()
        })
        panel.orderFrontRegardless()
        self.panel = panel
        hideTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.visibleSeconds))
            guard !Task.isCancelled else { return }
            self?.hide()
        }
    }

    func hide() {
        hideTask?.cancel()
        hideTask = nil
        panel?.orderOut(nil)
        panel = nil
    }
}
