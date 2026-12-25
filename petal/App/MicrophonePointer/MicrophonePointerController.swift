import AppKit
import SwiftUI
import WindowClient

@MainActor
final class MicrophonePointerController {
    private static let visibleSeconds = 12.0
    private static let screenEdgeInset: CGFloat = 8

    private let onClick: () -> Void
    private var panel: NSPanel?
    private var hideTask: Task<Void, Never>?
    private var iconObservers: [NSObjectProtocol] = []

    init(onClick: @escaping () -> Void) {
        self.onClick = onClick
    }

    /// Follows the icon, because macOS places it only after launch and moves it when other icons come and go.
    func show(under icon: NSStatusBarButton) {
        hide()
        guard let window = icon.window else { return }
        iconObservers = [NSWindow.didMoveNotification, NSWindow.didResizeNotification].map { name in
            NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self, weak icon] _ in
                MainActor.assumeIsolated {
                    guard let self, let icon else { return }
                    self.point(at: icon)
                }
            }
        }
        hideTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.visibleSeconds))
            guard !Task.isCancelled else { return }
            self?.hide()
        }
        point(at: icon)
    }

    func hide() {
        hideTask?.cancel()
        hideTask = nil
        iconObservers.forEach(NotificationCenter.default.removeObserver)
        iconObservers = []
        panel?.orderOut(nil)
        panel = nil
    }

    private func point(at icon: NSStatusBarButton) {
        guard let anchor = icon.frameOnScreen,
              let screen = NSScreen.screens.first(where: { $0.menuBarContains(anchor) })
        else {
            panel?.orderOut(nil)
            return
        }
        let size = MicrophonePointerView.size
        let limits = screen.visibleFrame.insetBy(dx: Self.screenEdgeInset, dy: 0)
        let x = min(max(anchor.midX - size.width / 2, limits.minX), limits.maxX - size.width)
        let y = min(anchor.minY, screen.visibleFrame.maxY) - size.height
        let view = MicrophonePointerView(tipX: anchor.midX - x) { [weak self] in
            self?.hide()
            self?.onClick()
        }

        let panel = panel ?? makePanel()
        if let hostingView = panel.contentView as? NSHostingView<MicrophonePointerView> {
            hostingView.rootView = view
        } else {
            panel.contentView = NSHostingView(windowContent: view)
        }
        panel.setFrame(NSRect(origin: CGPoint(x: x, y: y), size: size), display: true)
        panel.orderFrontRegardless()
        self.panel = panel
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        return panel
    }
}

extension NSStatusBarButton {
    var frameOnScreen: NSRect? {
        window?.convertToScreen(convert(bounds, to: nil))
    }
}

private extension NSScreen {
    func menuBarContains(_ rect: NSRect) -> Bool {
        let menuBarHeight = max(NSStatusBar.system.thickness, frame.maxY - visibleFrame.maxY)
        let menuBar = NSRect(x: frame.minX, y: frame.maxY - menuBarHeight, width: frame.width, height: menuBarHeight)
        return menuBar.contains(CGPoint(x: rect.midX, y: rect.midY))
    }
}
