@preconcurrency import ApplicationServices
import AppKit
import Foundation

/// The step list that follows System Settings at the Accessibility grant. A session ends when the
/// grant comes, when the user closes the list, or when System Settings quits. Its timer runs only
/// while System Settings is the front app.
@MainActor
final class AccessibilitySettingsGuide {
    static let shared = AccessibilitySettingsGuide()

    private static let settingsURL = URL(
        string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Accessibility"
    )!

    private let refreshInterval: TimeInterval = 0.15
    private var model: AccessibilityGuideModel?
    private var windowController: AccessibilityGuideWindowController?
    private var trackingTimer: Timer?
    private var observers: [NSObjectProtocol] = []
    private var onEnd: (() -> Void)?
    private var hasPresentedWindow = false

    private init() {}

    /// Opens System Settings at Accessibility with the step list, and returns when the session ends.
    func run() async {
        await withCheckedContinuation { continuation in
            end()
            onEnd = { continuation.resume() }
            let model = AccessibilityGuideModel()
            self.model = model
            windowController = AccessibilityGuideWindowController(
                model: model,
                onBack: { [weak self] in self?.end() }
            )
            hasPresentedWindow = false
            observeApplications()
            Self.registerRequest()
            showSettings()
            refresh()
        }
    }

    func showSettings() {
        NSWorkspace.shared.open(Self.settingsURL)
    }

    func end() {
        stopTimer()
        observers.forEach(NSWorkspace.shared.notificationCenter.removeObserver)
        observers = []
        windowController?.close()
        windowController = nil
        model = nil
        hasPresentedWindow = false

        let onEnd = onEnd
        self.onEnd = nil
        onEnd?()
    }

    /// The request puts Petal in the list of System Settings: under "Recently Requested" of
    /// the + button on macOS 27.3, and with a switch on earlier systems. A drag of the app into
    /// the list no longer works on macOS 27.3.
    private static func registerRequest() {
        _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
    }

    private func observeApplications() {
        let center = NSWorkspace.shared.notificationCenter
        observers = [
            center.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh() }
            },
            center.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { [weak self] notification in
                let application = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                guard application?.bundleIdentifier == AccessibilitySettingsWindowLocator.systemSettingsBundleIdentifier else { return }
                MainActor.assumeIsolated {
                    guard let self, self.hasPresentedWindow else { return }
                    self.end()
                }
            },
        ]
    }

    private func refresh() {
        if AXIsProcessTrusted() {
            end()
            return
        }

        guard AccessibilitySettingsWindowLocator.isSystemSettingsFrontmost else {
            stopTimer()
            windowController?.hide()
            return
        }

        startTimer()
        // System Settings is the front app before its window shows.
        guard let scene = AccessibilitySettingsWindowLocator.scene() else {
            windowController?.hide()
            return
        }
        model?.sceneChanged(scene)
        if hasPresentedWindow {
            windowController?.update(scene: scene)
        } else {
            windowController?.present(scene: scene)
            hasPresentedWindow = true
        }
    }

    private func startTimer() {
        guard trackingTimer == nil else { return }
        let timer = Timer(timeInterval: refreshInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        trackingTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func stopTimer() {
        trackingTimer?.invalidate()
        trackingTimer = nil
    }
}
