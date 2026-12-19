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
    let isConnected: Bool

    init(
        uid: String,
        name: String = "",
        transport: AudioDeviceTransportKind,
        isConnected: Bool = true
    ) {
        self.uid = uid
        self.name = name
        self.transport = transport
        self.isConnected = isConnected
    }
}

enum AudioInputRouting {
    /// When the user leaves Microphone on Default and macOS routes the default input to a Bluetooth
    /// headset (such as AirPods), opening that Bluetooth mic forces an A2DP-to-HFP profile switch
    /// that degrades music playback and adds startup handshake latency. Prefer a wired or built-in
    /// physical microphone instead, falling back to Bluetooth when no usable physical mic exists.
    static func preferredNonBluetoothDeviceUID(
        selectedInputID: String,
        defaultInputTransport: AudioDeviceTransportKind?,
        candidates: [AudioInputCandidate],
        isClamshellClosed: Bool
    ) -> String? {
        guard selectedInputID == AudioInputDevice.systemDefaultID else { return nil }
        guard defaultInputTransport == .bluetooth else { return nil }

        let connected = candidates.filter(\.isConnected)

        if let wired = connected
            .filter({ $0.transport == .wiredExternal })
            .sorted(by: candidateOrder)
            .first
        {
            return wired.uid
        }

        if !isClamshellClosed,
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

    nonisolated static func isMacBookClamshellClosed() -> Bool {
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

    nonisolated static func coreAudioTransportKindsByUID() -> [String: AudioDeviceTransportKind] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size
        ) == noErr, size > 0 else {
            return [:]
        }

        let count = Int(size) / MemoryLayout<AudioObjectID>.size
        var deviceIDs = Array(repeating: AudioObjectID(kAudioObjectUnknown), count: count)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size,
            &deviceIDs
        ) == noErr else {
            return [:]
        }

        var result: [String: AudioDeviceTransportKind] = [:]
        for deviceID in deviceIDs where deviceID != kAudioObjectUnknown {
            guard isDeviceAlive(deviceID), hasInputChannels(deviceID),
                  let uid = deviceUID(deviceID),
                  let transport = transportKind(deviceID)
            else { continue }
            result[uid] = transport
        }
        return result
    }

    nonisolated static func deviceUID(_ deviceID: AudioObjectID) -> String? {
        var uid: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &uid) == noErr else {
            return nil
        }
        return uid?.takeRetainedValue() as String?
    }

    nonisolated static func inputKind(uid: String) -> AudioInputKind? {
        var deviceID = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var cfUID = uid as CFString
        let status = withUnsafeMutablePointer(to: &cfUID) { uidPointer in
            AudioObjectGetPropertyData(
                AudioObjectID(kAudioObjectSystemObject), &address,
                UInt32(MemoryLayout<CFString>.size), uidPointer, &size, &deviceID
            )
        }
        guard status == noErr, deviceID != kAudioObjectUnknown,
              let transportType = transportType(deviceID)
        else { return nil }
        switch transportType {
        case kAudioDeviceTransportTypeBuiltIn: return .builtIn
        case kAudioDeviceTransportTypeUSB: return .usb
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE: return .bluetooth
        case kAudioDeviceTransportTypeVirtual, kAudioDeviceTransportTypeAggregate,
             kAudioDeviceTransportTypeAutoAggregate: return .virtual
        default: return .other
        }
    }

    nonisolated static func transportKind(_ deviceID: AudioObjectID) -> AudioDeviceTransportKind? {
        transportType(deviceID).map(AudioDeviceTransportKind.init(coreAudioTransportType:))
    }

    nonisolated private static func transportType(_ deviceID: AudioObjectID) -> UInt32? {
        var transportType: UInt32 = kAudioDeviceTransportTypeUnknown
        var size = UInt32(MemoryLayout<UInt32>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &transportType) == noErr else {
            return nil
        }
        return transportType
    }

    nonisolated private static func isDeviceAlive(_ deviceID: AudioObjectID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsAlive,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(deviceID, &address) else { return true }
        var alive: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &alive) == noErr else {
            return false
        }
        return alive != 0
    }

    nonisolated private static func hasInputChannels(_ deviceID: AudioObjectID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioObjectPropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &size) == noErr,
              size >= UInt32(MemoryLayout<AudioBufferList>.size)
        else {
            return false
        }

        let rawPointer = UnsafeMutableRawPointer.allocate(
            byteCount: Int(size),
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { rawPointer.deallocate() }

        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, rawPointer) == noErr else {
            return false
        }
        let bufferList = UnsafeMutableAudioBufferListPointer(
            rawPointer.assumingMemoryBound(to: AudioBufferList.self)
        )
        return bufferList.contains(where: { $0.mNumberChannels > 0 })
    }
}
