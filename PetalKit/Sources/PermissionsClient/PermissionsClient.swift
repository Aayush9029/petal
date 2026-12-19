@preconcurrency import ApplicationServices
import AppKit
import AVFoundation
import Dependencies
import DependenciesMacros
import Foundation
import ScreenCaptureKit
import ServiceManagement

public enum MicrophonePermissionState: Sendable {
    case notDetermined
    case denied
    case authorized
}

@DependencyClient
public struct PermissionsClient: Sendable {
    public var microphonePermissionState: @Sendable () async -> MicrophonePermissionState = { .notDetermined }
    public var requestMicrophonePermission: @Sendable () async -> Bool = { false }
    public var hasAccessibilityPermission: @Sendable () async -> Bool = { false }
    /// Opens System Settings with the step guide next to it, and returns the grant when the guide session ends.
    public var requestAccessibilityPermission: @Sendable () async -> Bool = { false }
    public var openMicrophonePrivacySettings: @Sendable () async -> Void = {}
    public var hasScreenRecordingPermission: @Sendable () async -> Bool = { false }
    public var requestScreenRecordingPermission: @Sendable () -> Bool = { false }
    public var launchAtLoginState: @Sendable () async -> LaunchAtLoginState = { .disabled }
    public var setLaunchAtLogin: @Sendable (Bool) async throws -> LaunchAtLoginState
    public var openLoginItemsSettings: @Sendable () async -> Void = {}
}

public enum LaunchAtLoginState: Sendable {
    case disabled
    case enabled
    /// macOS registered the login item, but the user must allow it in System Settings.
    case requiresApproval
}

extension PermissionsClient: DependencyKey {
    public static var liveValue: Self {
        Self(
            microphonePermissionState: {
                await MainActor.run { microphonePermissionStateLive() }
            },
            requestMicrophonePermission: {
                await requestMicrophonePermissionLive()
            },
            hasAccessibilityPermission: {
                await MainActor.run { AXIsProcessTrusted() }
            },
            requestAccessibilityPermission: {
                await AccessibilityRequest.shared.run()
            },
            openMicrophonePrivacySettings: {
                await MainActor.run { openMicrophonePrivacySettingsLive() }
            },
            hasScreenRecordingPermission: {
                // The preflight result can stay stale after the user allows access in System Settings, but ScreenCaptureKit sees the change.
                if CGPreflightScreenCaptureAccess() { return true }
                return (try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)) != nil
            },
            requestScreenRecordingPermission: { CGRequestScreenCaptureAccess() },
            launchAtLoginState: {
                LaunchAtLoginState(SMAppService.mainApp.status)
            },
            setLaunchAtLogin: { enabled in
                if enabled {
                    try SMAppService.mainApp.register()
                } else {
                    try await SMAppService.mainApp.unregister()
                }
                return LaunchAtLoginState(SMAppService.mainApp.status)
            },
            openLoginItemsSettings: {
                SMAppService.openSystemSettingsLoginItems()
            }
        )
    }
}

extension PermissionsClient: TestDependencyKey {
    public static var testValue: Self {
        Self(
            microphonePermissionState: { .authorized },
            requestMicrophonePermission: { true },
            hasAccessibilityPermission: { true },
            requestAccessibilityPermission: { true },
            openMicrophonePrivacySettings: {},
            hasScreenRecordingPermission: { true },
            requestScreenRecordingPermission: { true },
            launchAtLoginState: { .disabled },
            setLaunchAtLogin: { $0 ? .enabled : .disabled },
            openLoginItemsSettings: {}
        )
    }
}

private extension LaunchAtLoginState {
    init(_ status: SMAppService.Status) {
        switch status {
        case .enabled: self = .enabled
        case .requiresApproval: self = .requiresApproval
        default: self = .disabled
        }
    }
}

public extension DependencyValues {
    var permissionsClient: PermissionsClient {
        get { self[PermissionsClient.self] }
        set { self[PermissionsClient.self] = newValue }
    }
}

@MainActor
private func microphonePermissionStateLive() -> MicrophonePermissionState {
    let captureState = microphonePermissionStateFromCaptureDevice()

    let audioApplicationState: MicrophonePermissionState
    switch AVAudioApplication.shared.recordPermission {
    case .granted:
        audioApplicationState = .authorized
    case .undetermined:
        audioApplicationState = .notDetermined
    case .denied:
        audioApplicationState = .denied
    @unknown default:
        audioApplicationState = .denied
    }

    if captureState == .authorized || audioApplicationState == .authorized {
        return .authorized
    }

    if captureState == .notDetermined || audioApplicationState == .notDetermined {
        return .notDetermined
    }

    return .denied
}

private func requestMicrophonePermissionLive() async -> Bool {
    if await MainActor.run(body: { microphonePermissionStateLive() == .authorized }) {
        return true
    }

    if await AVAudioApplication.requestRecordPermission() { return true }

    if AVCaptureDevice.authorizationStatus(for: .audio) == .authorized {
        return true
    }

    if await AVCaptureDevice.requestAccess(for: .audio) { return true }

    return await MainActor.run(body: { microphonePermissionStateLive() == .authorized })
}

@MainActor
private func openMicrophonePrivacySettingsLive() {
    guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") else {
        return
    }

    NSWorkspace.shared.open(url)
}

@MainActor
private func microphonePermissionStateFromCaptureDevice() -> MicrophonePermissionState {
    switch AVCaptureDevice.authorizationStatus(for: .audio) {
    case .notDetermined:
        return .notDetermined
    case .restricted, .denied:
        return .denied
    case .authorized:
        return .authorized
    @unknown default:
        return .denied
    }
}
