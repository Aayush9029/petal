@preconcurrency import ApplicationServices
import AppKit

/// One Accessibility request at a time. A second request during an open session shows System
/// Settings again and waits for that session.
@MainActor
final class AccessibilityRequest {
    static let shared = AccessibilityRequest()

    private var request: Task<Bool, Never>?

    private init() {}

    func run() async -> Bool {
        if let request {
            AccessibilitySettingsGuide.shared.showSettings()
            return await request.value
        }
        let task = Task { @MainActor in
            if !AXIsProcessTrusted() {
                await resetAccessibilityEntry()
            }
            await AccessibilitySettingsGuide.shared.run()
            return AXIsProcessTrusted()
        }
        request = task
        let granted = await task.value
        request = nil
        if granted {
            // A process that read "no event access" before the grant keeps that answer until it
            // asks again. With the grant, the request shows no prompt.
            _ = CGRequestPostEventAccess()
        }
        // System Settings does not return to the app that made the request.
        NSApp.activate(ignoringOtherApps: true)
        return granted
    }

    /// A stale TCC entry can show access as enabled for an older signing identity.
    private func resetAccessibilityEntry() async {
        guard let bundleID = Bundle.main.bundleIdentifier else { return }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
        process.arguments = ["reset", "Accessibility", bundleID]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            process.terminationHandler = { _ in continuation.resume() }
            do {
                try process.run()
            } catch {
                process.terminationHandler = nil
                continuation.resume()
            }
        }
    }
}
