import AudioToolbox
import CoreAudio
import Foundation
import os
import Shared

public enum PlaybackDuckingError: LocalizedError, Sendable {
    case defaultOutputDeviceUnavailable
    case volumeUnavailable
    case volumeNotWritable

    public var errorDescription: String? {
        switch self {
        case .defaultOutputDeviceUnavailable:
            "Default output device is unavailable."
        case .volumeUnavailable:
            "Output volume is unavailable."
        case .volumeNotWritable:
            "Output volume cannot be changed."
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
    private static let volume = AudioHardware.address(
        kAudioHardwareServiceDeviceProperty_VirtualMainVolume, scope: kAudioDevicePropertyScopeOutput
    )
    private static let balance = AudioHardware.address(
        kAudioHardwareServiceDeviceProperty_VirtualMainBalance, scope: kAudioDevicePropertyScopeOutput
    )

    func defaultOutputDeviceID() throws -> AudioDeviceID {
        guard let deviceID = try AudioHardware.defaultDevice(kAudioHardwarePropertyDefaultOutputDevice) else {
            throw PlaybackDuckingError.defaultOutputDeviceUnavailable
        }
        return deviceID
    }

    func deviceUID(for deviceID: AudioDeviceID) -> String? {
        AudioHardware.uid(of: deviceID)
    }

    func deviceID(forUID uid: String) -> AudioDeviceID? {
        AudioHardware.device(uid: uid).flatMap { isDeviceAlive($0) ? $0 : nil }
    }

    func isDeviceAlive(_ deviceID: AudioDeviceID) -> Bool {
        AudioHardware.isAlive(deviceID)
    }

    func outputVolume(deviceID: AudioDeviceID) throws -> Float32 {
        guard AudioHardware.has(Self.volume, on: deviceID) else { throw PlaybackDuckingError.volumeUnavailable }
        return clamped(try AudioHardware.read(Self.volume, on: deviceID, initial: Float32()))
    }

    func setOutputVolume(_ volume: Float32, deviceID: AudioDeviceID) throws {
        guard AudioHardware.has(Self.volume, on: deviceID) else { throw PlaybackDuckingError.volumeUnavailable }
        guard try AudioHardware.canWrite(Self.volume, on: deviceID) else { throw PlaybackDuckingError.volumeNotWritable }
        try AudioHardware.write(clamped(volume), to: Self.volume, on: deviceID)
    }

    func outputBalance(deviceID: AudioDeviceID) -> Float32? {
        (try? AudioHardware.read(Self.balance, on: deviceID, initial: Float32())).map(clamped)
    }

    func setOutputBalance(_ balance: Float32, deviceID: AudioDeviceID) throws {
        guard AudioHardware.has(Self.balance, on: deviceID),
              try AudioHardware.canWrite(Self.balance, on: deviceID)
        else { return }
        try AudioHardware.write(clamped(balance), to: Self.balance, on: deviceID)
    }

    private func clamped(_ value: Float32) -> Float32 {
        max(0, min(1, value))
    }
}
