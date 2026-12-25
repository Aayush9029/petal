import CoreAudio
import Foundation
import IOKit
import Shared

enum AudioDeviceTransportKind: Equatable, Sendable {
    case builtIn
    case wiredExternal
    case bluetooth
    case other

    init(coreAudioTransportType: UInt32) {
        switch coreAudioTransportType {
        case kAudioDeviceTransportTypeBuiltIn:
            self = .builtIn
        case kAudioDeviceTransportTypeUSB,
             kAudioDeviceTransportTypeThunderbolt,
             kAudioDeviceTransportTypePCI,
             kAudioDeviceTransportTypeFireWire,
             kAudioDeviceTransportTypeAVB,
             kAudioDeviceTransportTypeHDMI,
             kAudioDeviceTransportTypeDisplayPort:
            self = .wiredExternal
        case kAudioDeviceTransportTypeBluetooth,
             kAudioDeviceTransportTypeBluetoothLE:
            self = .bluetooth
        default:
            self = .other
        }
    }
}

struct AudioInputCandidate: Equatable, Sendable {
    let uid: String
    let name: String
    let transport: AudioDeviceTransportKind
    var isConnected = true
}

enum AudioInputRouting {
    /// When the user leaves Microphone on Default and macOS routes the default input to a Bluetooth
    /// headset (such as AirPods), opening that Bluetooth mic forces an A2DP-to-HFP profile switch
    /// that degrades music playback and adds startup handshake latency. Prefer a wired or built-in
    /// physical microphone instead, falling back to Bluetooth when no usable physical mic exists.
    static func preferredNonBluetoothDeviceUID(
        selectedInputID: String,
        defaultInputTransport: AudioDeviceTransportKind?,
        candidates: @autoclosure () -> [AudioInputCandidate],
        isClamshellClosed: @autoclosure () -> Bool
    ) -> String? {
        guard selectedInputID == AudioInputDevice.systemDefaultID else { return nil }
        guard defaultInputTransport == .bluetooth else { return nil }

        let connected = candidates().filter(\.isConnected)

        if let wired = connected
            .filter({ $0.transport == .wiredExternal })
            .sorted(by: candidateOrder)
            .first
        {
            return wired.uid
        }

        if !isClamshellClosed(),
           let builtIn = connected
               .filter({ $0.transport == .builtIn })
               .sorted(by: candidateOrder)
               .first
        {
            return builtIn.uid
        }

        return nil
    }

    private static func candidateOrder(_ lhs: AudioInputCandidate, _ rhs: AudioInputCandidate) -> Bool {
        let comparison = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
        if comparison != .orderedSame {
            return comparison == .orderedAscending
        }
        return lhs.uid < rhs.uid
    }

    static func isMacBookClamshellClosed() -> Bool {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard service != IO_OBJECT_NULL else { return false }
        defer { IOObjectRelease(service) }

        let value = IORegistryEntryCreateCFProperty(
            service,
            "AppleClamshellState" as CFString,
            kCFAllocatorDefault,
            0
        )?.takeRetainedValue()
        return (value as? Bool) == true
    }

    static var defaultInputDevice: AudioObjectID? {
        try? AudioHardware.defaultDevice(kAudioHardwarePropertyDefaultInputDevice)
    }

    static func transportKind(of device: AudioObjectID) -> AudioDeviceTransportKind? {
        transportType(of: device).map(AudioDeviceTransportKind.init(coreAudioTransportType:))
    }

    static func inputKind(of device: AudioObjectID) -> AudioInputKind? {
        switch transportType(of: device) {
        case nil: nil
        case kAudioDeviceTransportTypeBuiltIn: .builtIn
        case kAudioDeviceTransportTypeUSB: .usb
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE: .bluetooth
        case kAudioDeviceTransportTypeVirtual, kAudioDeviceTransportTypeAggregate,
             kAudioDeviceTransportTypeAutoAggregate: .virtual
        default: .other
        }
    }

    private static func transportType(of device: AudioObjectID) -> UInt32? {
        try? AudioHardware.read(
            AudioHardware.address(kAudioDevicePropertyTransportType), on: device, initial: kAudioDeviceTransportTypeUnknown
        )
    }
}
