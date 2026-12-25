import AppFeature
import AppKit
import Observation
import Shared
import SwiftUI

@MainActor
final class StatusItemController: NSObject {
    private static let iconWidth: CGFloat = 22

    private let statusItem: NSStatusItem
    private let dropOverlay: DropOverlayView
    private let viewModel: MenuBarContentViewModel
    private var popup: PopupPanelController?
    private var seenMicrophoneReminders = 0
    private lazy var microphonePointer = MicrophonePointerController { [weak self] in
        self?.viewModel.requestMicrophonePermission()
    }

    private var animationTimer: Timer?
    private var animationTick = 0
    private var smoothedLevel: Double = 0
    private var isDropTargeted = false

    init(viewModel: MenuBarContentViewModel) {
        self.viewModel = viewModel
        self.statusItem = NSStatusBar.system.statusItem(withLength: Self.iconWidth)
        self.dropOverlay = DropOverlayView(frame: .zero)
        super.init()

        if let button = statusItem.button {
            dropOverlay.frame = button.bounds
            dropOverlay.autoresizingMask = [.width, .height]
            dropOverlay.onDropURLs = { [weak self] urls in self?.handleDroppedURLs(urls) }
            dropOverlay.onDropTargetedChanged = { [weak self] isTargeted in
                self?.dropTargetedChanged(isTargeted)
            }
            dropOverlay.onClick = { [weak self] in self?.statusItemClicked() }
            button.addSubview(dropOverlay)
            // The overlay takes mouse clicks. The action lets VoiceOver press the button.
            button.target = self
            button.action = #selector(statusItemClicked)
            button.setAccessibilityLabel("Petal")
        }

        popup = PopupPanelController(
            content: MenuBarPopover(viewModel: viewModel, dismiss: { [weak self] in
                self?.popup?.dismiss()
            })
        ) { [weak self] in
            self?.statusItem.button?.highlight(false)
            self?.viewModel.isPopupVisible = false
        }

        observeViewModel()
        observeMicrophoneReminders()
    }

    private func observeMicrophoneReminders() {
        withObservationTracking {
            updateMicrophonePointer()
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.observeMicrophoneReminders()
            }
        }
    }

    private func updateMicrophonePointer() {
        let reminders = viewModel.microphoneReminders
        guard viewModel.needsMicrophonePermission, !viewModel.isPopupVisible else {
            seenMicrophoneReminders = reminders
            microphonePointer.hide()
            return
        }
        guard reminders != seenMicrophoneReminders, let anchor = buttonFrame else { return }
        seenMicrophoneReminders = reminders
        microphonePointer.show(below: anchor)
    }

    @objc private func statusItemClicked() {
        guard let popup else { return }
        if popup.isVisible || popup.wasJustDismissed {
            popup.dismiss()
            return
        }
        guard let anchor = buttonFrame else { return }
        viewModel.isPopupVisible = true
        popup.show(below: anchor)
        statusItem.button?.highlight(true)
    }

    private var buttonFrame: NSRect? {
        guard let button = statusItem.button, let window = button.window else { return nil }
        return window.convertToScreen(button.convert(button.bounds, to: nil))
    }

    private func observeViewModel() {
        withObservationTracking {
            applyStatus()
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.observeViewModel()
            }
        }
    }

    private func applyStatus() {
        guard let button = statusItem.button else { return }
        if isDropTargeted {
            stopAnimating()
            button.toolTip = "Drop audio file to transcribe"
            button.image = MenuBarIconRenderer.dropTarget
            return
        }

        // Audio level must not be read here: it changes every frame and would re-run this whole pass through observation tracking.
        let state = viewModel.iconState
        button.toolTip = "Petal — \(viewModel.statusTitle)"
        button.setAccessibilityValue(viewModel.statusTitle)

        if state.isAnimated {
            startAnimating()
        } else {
            stopAnimating()
            button.image = staticImage(for: state)
        }
    }

    private func startAnimating() {
        guard animationTimer == nil else { return }
        animationTick = 0
        let timer = Timer(timeInterval: 1.0 / 24.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.renderAnimationFrame() }
        }
        RunLoop.main.add(timer, forMode: .common)
        animationTimer = timer
    }

    private func stopAnimating() {
        animationTimer?.invalidate()
        animationTimer = nil
        smoothedLevel = 0
    }

    private func renderAnimationFrame() {
        guard let button = statusItem.button else { return }
        animationTick += 1
        switch viewModel.iconState {
        case .recording:
            // Fast attack, slow decay: symmetric smoothing reads as flicker at 24fps.
            let target = viewModel.audioLevel
            let coefficient = target > smoothedLevel ? 0.5 : 0.2
            smoothedLevel += (target - smoothedLevel) * coefficient
            show(MenuBarIconRenderer.recording(level: smoothedLevel), on: button)
        case .working:
            show(MenuBarIconRenderer.working(tick: animationTick), on: button)
        case .idle, .error:
            stopAnimating()
            button.image = staticImage(for: viewModel.iconState)
        }
    }

    /// Each new image makes the window server redraw the menu bar on every display.
    private func show(_ image: NSImage, on button: NSStatusBarButton) {
        guard button.image !== image else { return }
        button.image = image
    }

    private func staticImage(for state: MenuBarIconState) -> NSImage? {
        switch state {
        case .idle:
            return MenuBarIconRenderer.idlePetal
        case .error:
            return MenuBarIconRenderer.error
        case .recording, .working:
            return nil
        }
    }

    private func handleDroppedURLs(_ urls: [URL]) {
        Task { await viewModel.audioFilesDropped(urls) }
    }

    private func dropTargetedChanged(_ isTargeted: Bool) {
        guard isDropTargeted != isTargeted else { return }
        isDropTargeted = isTargeted
        applyStatus()
    }
}

@MainActor
private final class DropOverlayView: NSView {
    var onDropURLs: (([URL]) -> Void)?
    var onDropTargetedChanged: ((Bool) -> Void)?
    var onClick: (() -> Void)?
    private var acceptsDrop = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes([.fileURL])
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        registerForDraggedTypes([.fileURL])
    }

    override func mouseDown(with event: NSEvent) {
        onClick?()
    }

    override func rightMouseDown(with event: NSEvent) {
        onClick?()
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        acceptsDrop = AudioFileDropValidator.validate(Self.fileURLs(in: sender)).is(\.accepted)
        guard acceptsDrop else { return [] }
        onDropTargetedChanged?(true)
        return .copy
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        acceptsDrop ? .copy : []
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        onDropTargetedChanged?(false)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let urls = Self.fileURLs(in: sender)
        onDropTargetedChanged?(false)
        onDropURLs?(urls)
        return !urls.isEmpty
    }

    private static func fileURLs(in drag: NSDraggingInfo) -> [URL] {
        drag.draggingPasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL] ?? []
    }
}
