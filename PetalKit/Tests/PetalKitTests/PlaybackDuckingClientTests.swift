import CoreAudio
import Synchronization
import Testing
@testable import PlaybackDuckingClient

struct PlaybackDuckingClientTests {
    @Test
    func duckingAndRestoringPreservesStereoBalanceWhenCoreAudioDrifts() async throws {
        let hardware = FakeOutputHardware(
            defaultDeviceID: 42,
            devices: [
                42: .init(uid: "airpods-out", alive: true, volume: 0.8, balance: 0.5, driftBalanceOnVolumeSet: 0.72)
            ]
        )
        let runtime = LivePlaybackDuckingRuntime(hardware: hardware)

        try await runtime.startDucking()
        #expect(abs(hardware.volume(for: 42) - 0.4) < 0.001)
        #expect(abs((hardware.balance(for: 42) ?? -1) - 0.5) < 0.001)

        await runtime.stopDucking()
        #expect(abs(hardware.volume(for: 42) - 0.8) < 0.001)
        #expect(abs((hardware.balance(for: 42) ?? -1) - 0.5) < 0.001)
    }

    @Test
    func duckingPreservesCustomUserBalanceAndResolvesReconnectedDeviceByUID() async throws {
        let hardware = FakeOutputHardware(
            defaultDeviceID: 10,
            devices: [
                10: .init(uid: "airpods-out", alive: true, volume: 0.6, balance: 0.35, driftBalanceOnVolumeSet: 0.65)
            ]
        )
        let runtime = LivePlaybackDuckingRuntime(hardware: hardware)

        try await runtime.startDucking()
        #expect(abs(hardware.volume(for: 10) - 0.3) < 0.001)
        #expect(abs((hardware.balance(for: 10) ?? -1) - 0.35) < 0.001)

        // Simulate AirPods reconnecting with a new AudioDeviceID but the same CoreAudio UID.
        hardware.replaceDevice(
            oldID: 10,
            newID: 99,
            state: .init(uid: "airpods-out", alive: true, volume: 0.3, balance: 0.5, driftBalanceOnVolumeSet: 0.8)
        )

        await runtime.stopDucking()
        #expect(abs(hardware.volume(for: 99) - 0.6) < 0.001)
        #expect(abs((hardware.balance(for: 99) ?? -1) - 0.35) < 0.001)
    }

    @Test
    func duckingSkipsHardwareWritesWhenOutputIsAlreadyMuted() async throws {
        let hardware = FakeOutputHardware(
            defaultDeviceID: 7,
            devices: [
                7: .init(uid: "airpods-out", alive: true, volume: 0, balance: 0.5, driftBalanceOnVolumeSet: 0.9)
            ]
        )
        let runtime = LivePlaybackDuckingRuntime(hardware: hardware)

        try await runtime.startDucking()
        await runtime.stopDucking()

        #expect(hardware.volumeWriteCount == 0)
        #expect(hardware.balanceWriteCount == 0)
    }
}

private final class FakeOutputHardware: PlaybackOutputHardware, @unchecked Sendable {
    struct DeviceState {
        var uid: String
        var alive: Bool
        var volume: Float32
        var balance: Float32?
        var driftBalanceOnVolumeSet: Float32?
    }

    private struct Storage {
        var defaultDeviceID: AudioDeviceID
        var devices: [AudioDeviceID: DeviceState]
        var volumeWriteCount = 0
        var balanceWriteCount = 0
    }

    private let storage: Mutex<Storage>

    init(defaultDeviceID: AudioDeviceID, devices: [AudioDeviceID: DeviceState]) {
        storage = Mutex(Storage(defaultDeviceID: defaultDeviceID, devices: devices))
    }

    var volumeWriteCount: Int { storage.withLock(\.volumeWriteCount) }
    var balanceWriteCount: Int { storage.withLock(\.balanceWriteCount) }

    func volume(for id: AudioDeviceID) -> Float32 {
        storage.withLock { $0.devices[id]?.volume ?? -1 }
    }

    func balance(for id: AudioDeviceID) -> Float32? {
        storage.withLock { $0.devices[id]?.balance }
    }

    func replaceDevice(oldID: AudioDeviceID, newID: AudioDeviceID, state: DeviceState) {
        storage.withLock {
            $0.devices[oldID]?.alive = false
            $0.devices[newID] = state
            $0.defaultDeviceID = newID
        }
    }

    func defaultOutputDeviceID() throws -> AudioDeviceID {
        storage.withLock(\.defaultDeviceID)
    }

    func deviceUID(for deviceID: AudioDeviceID) -> String? {
        storage.withLock { $0.devices[deviceID]?.uid }
    }

    func deviceID(forUID uid: String) -> AudioDeviceID? {
        storage.withLock { storage in
            storage.devices.first { $0.value.alive && $0.value.uid == uid }?.key
        }
    }

    func isDeviceAlive(_ deviceID: AudioDeviceID) -> Bool {
        storage.withLock { $0.devices[deviceID]?.alive ?? false }
    }

    func outputVolume(deviceID: AudioDeviceID) throws -> Float32 {
        guard let volume = storage.withLock({ $0.devices[deviceID]?.volume }) else {
            throw PlaybackDuckingError.volumeUnavailable
        }
        return volume
    }

    func setOutputVolume(_ volume: Float32, deviceID: AudioDeviceID) throws {
        try storage.withLock { storage in
            guard var state = storage.devices[deviceID] else {
                throw PlaybackDuckingError.volumeUnavailable
            }
            state.volume = volume
            if let drifted = state.driftBalanceOnVolumeSet, state.balance != nil {
                state.balance = drifted
            }
            storage.devices[deviceID] = state
            storage.volumeWriteCount += 1
        }
    }

    func outputBalance(deviceID: AudioDeviceID) -> Float32? {
        storage.withLock { $0.devices[deviceID]?.balance }
    }

    func setOutputBalance(_ balance: Float32, deviceID: AudioDeviceID) throws {
        storage.withLock { storage in
            guard var state = storage.devices[deviceID] else { return }
            state.balance = balance
            storage.devices[deviceID] = state
            storage.balanceWriteCount += 1
        }
    }
}
