@preconcurrency import AVFoundation
import Foundation
import Shared

struct AudioCaptureConfiguration: Sendable, Equatable {
    let inputDeviceID: String
    let defaultInputUID: String?
    let resolvedCaptureUID: String?
    let streaming: Bool

    var usesSystemDefault: Bool { inputDeviceID == AudioInputDevice.systemDefaultID }

    func canReuse(
        for requested: Self,
        captureDeviceID: String?,
        captureDeviceIsConnected: Bool = true
    ) -> Bool {
        guard inputDeviceID == requested.inputDeviceID,
              resolvedCaptureUID == requested.resolvedCaptureUID,
              streaming == requested.streaming
        else { return false }
        if usesSystemDefault {
            guard let defaultInputUID, defaultInputUID == requested.defaultInputUID else { return false }
        }
        if let captureDeviceID {
            guard captureDeviceIsConnected else { return false }
            if let resolvedCaptureUID {
                return captureDeviceID == resolvedCaptureUID
            }
            return usesSystemDefault || captureDeviceID == inputDeviceID
        }
        return usesSystemDefault && resolvedCaptureUID == nil && !streaming
    }
}

extension AudioCaptureConfiguration {
    /// The user's choice of microphone, applied to the devices that macOS has now.
    static func current(streaming: Bool) -> Self {
        @SharedReader(.selectedAudioInputDeviceID) var inputDeviceID
        let defaultInput = AudioInputRouting.defaultInputDevice
        return Self(
            inputDeviceID: inputDeviceID,
            defaultInputUID: defaultInput.flatMap(AudioHardware.uid(of:)),
            resolvedCaptureUID: AudioInputRouting.preferredNonBluetoothDeviceUID(
                selectedInputID: inputDeviceID,
                defaultInputTransport: defaultInput.flatMap(AudioInputRouting.transportKind(of:)),
                candidates: AVCaptureDevice.audioInputs.map(AudioInputCandidate.init),
                isClamshellClosed: AudioInputRouting.isMacBookClamshellClosed()
            ),
            streaming: streaming
        )
    }

    /// The device to open with a capture session, or `nil` to record the system's default input.
    func captureDevice(needsCaptureFallback: Bool) -> AVCaptureDevice? {
        if !usesSystemDefault, let selected = AVCaptureDevice.audioInputs.first(where: { $0.uniqueID == inputDeviceID }) {
            return selected
        }
        if let resolvedCaptureUID,
           let preferred = AVCaptureDevice.audioInputs.first(where: { $0.uniqueID == resolvedCaptureUID && $0.isConnected })
        {
            return preferred
        }
        return streaming || needsCaptureFallback ? fallbackCaptureDevice() : nil
    }

    func fallbackCaptureDevice() -> AVCaptureDevice? {
        let devices = AVCaptureDevice.audioInputs.filter(\.isConnected)
        // AVCaptureDevice.default can differ from the input that the user set in System Settings.
        func connected(_ uid: String?) -> AVCaptureDevice? { devices.first { $0.uniqueID == uid } }
        return connected(defaultInputUID) ?? connected(AVCaptureDevice.default(for: .audio)?.uniqueID) ?? devices.first
    }
}

extension AudioInputDevice {
    static func available() -> [AudioInputDevice] {
        var inputDevices: [AudioInputDevice] = [.systemDefault]
        for device in AVCaptureDevice.audioInputs.sorted(by: { $0.localizedName.localizedCaseInsensitiveCompare($1.localizedName) == .orderedAscending }) {
            guard !inputDevices.contains(where: { $0.id == device.uniqueID }) else { continue }
            inputDevices.append(AudioInputDevice(id: device.uniqueID, name: device.localizedName))
        }
        return inputDevices
    }
}

private extension AudioInputCandidate {
    init(_ device: AVCaptureDevice) {
        let hardware = AudioHardware.device(uid: device.uniqueID).flatMap { AudioHardware.isAlive($0) ? $0 : nil }
        self.init(
            uid: device.uniqueID,
            name: device.localizedName,
            transport: hardware.flatMap(AudioInputRouting.transportKind(of:)) ?? .other,
            isConnected: device.isConnected
        )
    }
}

private extension AVCaptureDevice {
    static var audioInputs: [AVCaptureDevice] {
        DiscoverySession(deviceTypes: [.microphone, .external], mediaType: .audio, position: .unspecified).devices
    }
}
