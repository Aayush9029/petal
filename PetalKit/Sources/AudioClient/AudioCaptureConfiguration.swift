import Foundation

struct AudioCaptureConfiguration: Sendable, Equatable {
    let inputDeviceID: String
    let defaultInputUID: String?
    let resolvedCaptureUID: String?
    let streaming: Bool

    init(
        inputDeviceID: String,
        defaultInputUID: String?,
        resolvedCaptureUID: String? = nil,
        streaming: Bool
    ) {
        self.inputDeviceID = inputDeviceID
        self.defaultInputUID = defaultInputUID
        self.resolvedCaptureUID = resolvedCaptureUID
        self.streaming = streaming
    }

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
