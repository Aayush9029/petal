import CoreAudio
import Foundation

package struct AudioHardwareError: LocalizedError, Sendable {
    let status: OSStatus

    package var errorDescription: String? {
        "CoreAudio operation failed with status \(status)."
    }
}

/// Properties of the Core Audio system object and of its devices.
package enum AudioHardware {
    package static let system = AudioObjectID(kAudioObjectSystemObject)

    package static func address(
        _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    package static func has(_ address: AudioObjectPropertyAddress, on object: AudioObjectID) -> Bool {
        var address = address
        return AudioObjectHasProperty(object, &address)
    }

    package static func canWrite(_ address: AudioObjectPropertyAddress, on object: AudioObjectID) throws -> Bool {
        var address = address
        var isSettable = DarwinBoolean(false)
        try check(AudioObjectIsPropertySettable(object, &address, &isSettable))
        return isSettable.boolValue
    }

    package static func read<Value: BitwiseCopyable>(
        _ address: AudioObjectPropertyAddress,
        on object: AudioObjectID = system,
        initial: Value
    ) throws -> Value {
        var address = address
        var value = initial
        var size = UInt32(MemoryLayout<Value>.size)
        try check(AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value))
        return value
    }

    package static func write<Value: BitwiseCopyable>(
        _ value: Value,
        to address: AudioObjectPropertyAddress,
        on object: AudioObjectID
    ) throws {
        var address = address
        var value = value
        try check(AudioObjectSetPropertyData(object, &address, 0, nil, UInt32(MemoryLayout<Value>.size), &value))
    }

    /// The device that a selector such as `kAudioHardwarePropertyDefaultInputDevice` names.
    package static func defaultDevice(_ selector: AudioObjectPropertySelector) throws -> AudioObjectID? {
        let device = try read(address(selector), initial: AudioObjectID(kAudioObjectUnknown))
        return device == kAudioObjectUnknown ? nil : device
    }

    package static func device(uid: String) -> AudioObjectID? {
        var address = address(kAudioHardwarePropertyTranslateUIDToDevice)
        var uid = uid as CFString
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = withUnsafeMutablePointer(to: &uid) {
            AudioObjectGetPropertyData(system, &address, UInt32(MemoryLayout<CFString>.size), $0, &size, &device)
        }
        return status == noErr && device != kAudioObjectUnknown ? device : nil
    }

    package static func uid(of device: AudioObjectID) -> String? {
        let uid = try? read(address(kAudioDevicePropertyDeviceUID), on: device, initial: Unmanaged<CFString>?.none)
        return uid?.takeRetainedValue() as String?
    }

    package static func isAlive(_ device: AudioObjectID) -> Bool {
        let isAlive = try? read(address(kAudioDevicePropertyDeviceIsAlive), on: device, initial: UInt32(0))
        return (isAlive ?? 0) != 0
    }

    private static func check(_ status: OSStatus) throws {
        guard status == noErr else { throw AudioHardwareError(status: status) }
    }
}
