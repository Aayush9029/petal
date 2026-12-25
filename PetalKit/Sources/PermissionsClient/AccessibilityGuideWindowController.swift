import AppKit
import SwiftUI

@MainActor
final class AccessibilityGuideWindowController: NSWindowController {
    private static let widthRange: ClosedRange<CGFloat> = 190...260
    private static let gap: CGFloat = 6
    private static let edgeInset: CGFloat = 4
    private static let topOffset: CGFloat = 96

    private let hostingController: NSHostingController<AccessibilityGuideView>

    init(model: AccessibilityGuideModel, onBack: @escaping () -> Void) {
        hostingController = NSHostingController(
            rootView: AccessibilityGuideView(model: model, onBack: onBack)
        )
        hostingController.sizingOptions = []
        let window = AccessibilityGuidePanel(
            contentRect: NSRect(origin: .zero, size: NSSize(width: Self.widthRange.upperBound, height: 300)),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        super.init(window: window)

        configure(window)
        window.contentView = makeBackgroundView(contentView: hostingController.view)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func present(scene: AccessibilitySettingsScene) {
        guard let window else { return }
        let targetFrame = frame(for: scene)

        window.setFrame(targetFrame, display: true)
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            window.alphaValue = 1
            window.orderFrontRegardless()
            return
        }

        window.alphaValue = 0
        window.orderFrontRegardless()

        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.24
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            window.animator().alphaValue = 1
        }
    }

    func update(scene: AccessibilitySettingsScene) {
        guard let window else { return }
        let targetFrame = frame(for: scene)
        if window.frame != targetFrame {
            window.setFrame(targetFrame, display: true)
        }
        window.orderFrontRegardless()
    }

    func hide() {
        window?.orderOut(nil)
    }

    override func close() {
        window?.orderOut(nil)
        super.close()
    }

    private func configure(_ window: NSWindow) {
        window.isOpaque = false
        window.backgroundColor = .clear
        window.level = .statusBar
        window.hasShadow = true
        window.hidesOnDeactivate = false
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        window.collectionBehavior = [
            .canJoinAllSpaces,
            .stationary,
            .ignoresCycle,
            .fullScreenAuxiliary,
        ]
    }

    private func makeBackgroundView(contentView: NSView) -> NSView {
        let frame = window?.contentLayoutRect ?? .zero
        contentView.frame = frame
        contentView.autoresizingMask = [.width, .height]

        if #available(macOS 26.0, *),
           !NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency {
            let glassView = NSGlassEffectView(frame: frame)
            glassView.style = .regular
            glassView.cornerRadius = 22
            glassView.contentView = contentView
            return glassView
        }

        let materialView = NSVisualEffectView(frame: frame)
        materialView.material = .hudWindow
        materialView.blendingMode = .behindWindow
        materialView.state = .active
        materialView.wantsLayer = true
        materialView.layer?.cornerRadius = 22
        materialView.layer?.masksToBounds = true
        materialView.layer?.borderWidth = 0.5
        materialView.layer?.borderColor = NSColor.separatorColor
            .withAlphaComponent(0.22)
            .cgColor
        materialView.addSubview(contentView)
        return materialView
    }

    /// The panel stays next to System Settings, on the side that has more room. With little
    /// room, the panel becomes narrower. With no room, it covers the edge of System Settings.
    private func frame(for scene: AccessibilitySettingsScene) -> NSRect {
        let settings = scene.frame
        let visible = scene.visibleFrame
        let roomRight = visible.maxX - Self.edgeInset - Self.gap - settings.maxX
        let roomLeft = settings.minX - Self.gap - Self.edgeInset - visible.minX
        let isOnRight = roomRight >= Self.widthRange.lowerBound || roomRight >= roomLeft
        let width = min(max(isOnRight ? roomRight : roomLeft, Self.widthRange.lowerBound), Self.widthRange.upperBound)
        let height = hostingController.sizeThatFits(
            in: CGSize(width: width, height: .greatestFiniteMagnitude)
        ).height

        let preferredX = isOnRight ? settings.maxX + Self.gap : settings.minX - Self.gap - width
        let preferredY = settings.maxY - Self.topOffset - height
        return NSRect(
            x: min(max(preferredX, visible.minX + Self.edgeInset), visible.maxX - width - Self.edgeInset),
            y: min(max(preferredY, visible.minY + Self.edgeInset), visible.maxY - height - Self.edgeInset),
            width: width,
            height: height
        )
    }
}
