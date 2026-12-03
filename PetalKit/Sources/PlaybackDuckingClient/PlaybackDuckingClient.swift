import AudioToolbox
import CoreAudio
import Dependencies
import DependenciesMacros
import Foundation
import os

public enum PlaybackDuckingError: LocalizedError, Sendable {
    case defaultOutputDeviceUnavailable
    case volumeUnavailable
    case volumeNotWritable
    case coreAudio(OSStatus)

    public var errorDescription: String? {
        switch self {
        case .defaultOutputDeviceUnavailable:
            "Default output device is unavailable."
        case .volumeUnavailable:
            "Output volume is unavailable."
        case .volumeNotWritable:
            "Output volume cannot be changed."
        case let .coreAudio(status):
            "CoreAudio volume operation failed with status \(status)."
        }
    }
}

@DependencyClient
public struct PlaybackDuckingClient: Sendable {
    public var startDucking: @Sendable () async throws -> Void
    public var stopDucking: @Sendable () async -> Void = {}
}

extension PlaybackDuckingClient: DependencyKey {
    public static var liveValue: Self {
        Self(
            startDucking: {
                try await LivePlaybackDuckingRuntime.shared.startDucking()
            },
            stopDucking: {
                await LivePlaybackDuckingRuntime.shared.stopDucking()
            }
        )
    }
}

extension PlaybackDuckingClient: TestDependencyKey {
    public static var testValue: Self {
        Self(
            startDucking: {},
            stopDucking: {}
        )
    }
}

public extension DependencyValues {
    var playbackDuckingClient: PlaybackDuckingClient {
        get { self[PlaybackDuckingClient.self] }
        set { self[PlaybackDuckingClient.self] = newValue }
    }
}

protocol PlaybackOutputHardware: Sendable {
    func defaultOutputDeviceID() throws -> AudioDeviceID
    func deviceUID(for deviceID: AudioDeviceID) -> String?
    func deviceID(forUID uid: String) -> AudioDeviceID?
    func isDeviceAlive(_ deviceID: AudioDeviceID) -> Bool
    func outputVolume(deviceID: AudioDeviceID) throws -> Float32
    func setOutputVolume(_ volume: Float32, deviceID: AudioDeviceID) throws
    func outputBalance(deviceID: AudioDeviceID) -> Float32?
    func setOutputBalance(_ balance: Float32, deviceID: AudioDeviceID) throws
}

actor LivePlaybackDuckingRuntime {
    static let shared = LivePlaybackDuckingRuntime(hardware: LiveCoreAudioOutputHardware())

    private let logger = Logger(subsystem: "com.optimalapps.petal", category: "PlaybackDuckingClient")
    private let hardware: any PlaybackOutputHardware
    private var restoreState: RestoreState?

    private static let minimumDuckableVolume: Float32 = 0.0001
    private static let balanceTolerance: Float32 = 0.001

    init(hardware: any PlaybackOutputHardware) {
        self.hardware = hardware
    }

    func startDucking() throws {
        guard restoreState == nil else { return }

        let deviceID = try hardware.defaultOutputDeviceID()
        let deviceUID = hardware.deviceUID(for: deviceID)
        let volume = try hardware.outputVolume(deviceID: deviceID)
        guard volume > Self.minimumDuckableVolume else { return }

        let balance = hardware.outputBalance(deviceID: deviceID)
        try hardware.setOutputVolume(max(0, min(1, volume * 0.5)), deviceID: deviceID)
        restoreBalanceIfDrifted(balance, on: deviceID)
        restoreState = RestoreState(
            deviceID: deviceID,
            deviceUID: deviceUID,
            volume: volume,
            balance: balance
        )
        logger.debug("System output volume ducked")
    }

    func stopDucking() {
        guard let state = restoreState else { return }
        restoreState = nil

        let targetDeviceID = resolvedRestoreDeviceID(for: state)
        do {
            try hardware.setOutputVolume(state.volume, deviceID: targetDeviceID)
            restoreBalanceIfDrifted(state.balance, on: targetDeviceID)
            logger.debug("System output volume restored")
        } catch {
            logger.error("Failed to restore system output volume: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func resolvedRestoreDeviceID(for state: RestoreState) -> AudioDeviceID {
        if hardware.isDeviceAlive(state.deviceID) {
            return state.deviceID
        }
        if let uid = state.deviceUID, let reconnectedID = hardware.deviceID(forUID: uid) {
            return reconnectedID
        }
        return state.deviceID
    }

    private func restoreBalanceIfDrifted(_ expectedBalance: Float32?, on deviceID: AudioDeviceID) {
        guard let expectedBalance else { return }
        if let current = hardware.outputBalance(deviceID: deviceID),
           abs(current - expectedBalance) <= Self.balanceTolerance
        {
            return
        }
        do {
            try hardware.setOutputBalance(expectedBalance, deviceID: deviceID)
        } catch {
            logger.debug("Could not restore output stereo balance: \(error.localizedDescription, privacy: .public)")
        }
    }

    private struct RestoreState {
        var deviceID: AudioDeviceID
        var deviceUID: String?
        var volume: Float32
        var balance: Float32?
    }
}

private struct LiveCoreAudioOutputHardware: PlaybackOutputHardware {
    func defaultOutputDeviceID() throws -> AudioDeviceID {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var deviceID = AudioDeviceID()
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size,
            &deviceID
        )
        guard status == noErr else { throw PlaybackDuckingError.coreAudio(status) }
        guard deviceID != kAudioObjectUnknown else {
            throw PlaybackDuckingError.defaultOutputDeviceUnavailable
        }
        return deviceID
    }

    func deviceUID(for deviceID: AudioDeviceID) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var uid: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &uid) == noErr else {
            return nil
        }
        return uid?.takeRetainedValue() as String?
    }

    func deviceID(forUID uid: String) -> AudioDeviceID? {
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
            return nil
        }

        let count = Int(size) / MemoryLayout<AudioDeviceID>.size
        var deviceIDs = Array(repeating: AudioDeviceID(kAudioObjectUnknown), count: count)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size,
            &deviceIDs
        ) == noErr else {
            return nil
        }

        return deviceIDs.first { id in
            id != kAudioObjectUnknown && isDeviceAlive(id) && deviceUID(for: id) == uid
        }
    }

    func isDeviceAlive(_ deviceID: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsAlive,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(deviceID, &address) else { return false }
        var alive: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &alive) == noErr else {
            return false
        }
        return alive != 0
    }

    func outputVolume(deviceID: AudioDeviceID) throws -> Float32 {
        var address = volumeAddress()
        guard AudioObjectHasProperty(deviceID, &address) else {
            throw PlaybackDuckingError.volumeUnavailable
        }

        var volume = Float32()
        var size = UInt32(MemoryLayout<Float32>.size)
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &volume)
        guard status == noErr else { throw PlaybackDuckingError.coreAudio(status) }
        return max(0, min(1, volume))
    }

    func setOutputVolume(_ volume: Float32, deviceID: AudioDeviceID) throws {
        var address = volumeAddress()
        guard AudioObjectHasProperty(deviceID, &address) else {
            throw PlaybackDuckingError.volumeUnavailable
        }

        var isSettable = DarwinBoolean(false)
        let settableStatus = AudioObjectIsPropertySettable(deviceID, &address, &isSettable)
        guard settableStatus == noErr else {
            throw PlaybackDuckingError.coreAudio(settableStatus)
        }
        guard isSettable.boolValue else {
            throw PlaybackDuckingError.volumeNotWritable
        }

        var mutableVolume = max(0, min(1, volume))
        let status = AudioObjectSetPropertyData(
            deviceID,
            &address,
            0,
            nil,
            UInt32(MemoryLayout<Float32>.size),
            &mutableVolume
        )
        guard status == noErr else { throw PlaybackDuckingError.coreAudio(status) }
    }

    func outputBalance(deviceID: AudioDeviceID) -> Float32? {
        var address = balanceAddress()
        guard AudioObjectHasProperty(deviceID, &address) else { return nil }

        var balance = Float32()
        var size = UInt32(MemoryLayout<Float32>.size)
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &balance) == noErr else {
            return nil
        }
        return max(0, min(1, balance))
    }

    func setOutputBalance(_ balance: Float32, deviceID: AudioDeviceID) throws {
        var address = balanceAddress()
        guard AudioObjectHasProperty(deviceID, &address) else { return }

        var isSettable = DarwinBoolean(false)
        let settableStatus = AudioObjectIsPropertySettable(deviceID, &address, &isSettable)
        guard settableStatus == noErr else {
            throw PlaybackDuckingError.coreAudio(settableStatus)
        }
        guard isSettable.boolValue else { return }

        var mutableBalance = max(0, min(1, balance))
        let status = AudioObjectSetPropertyData(
            deviceID,
            &address,
            0,
            nil,
            UInt32(MemoryLayout<Float32>.size),
            &mutableBalance
        )
        guard status == noErr else { throw PlaybackDuckingError.coreAudio(status) }
    }

    private func volumeAddress() -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
    }

    private func balanceAddress() -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainBalance,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
    }
}
