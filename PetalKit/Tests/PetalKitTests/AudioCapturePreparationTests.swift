import Foundation
import Shared
import Testing
@testable import AudioClient

struct AudioCapturePreparationTests {
    private func configuration(
        input: String = AudioInputDevice.systemDefaultID,
        defaultUID: String? = "built-in",
        resolvedCaptureUID: String? = nil,
        streaming: Bool = false
    ) -> AudioCaptureConfiguration {
        AudioCaptureConfiguration(
            inputDeviceID: input,
            defaultInputUID: defaultUID,
            resolvedCaptureUID: resolvedCaptureUID,
            streaming: streaming
        )
    }

    @Test
    func reuseInvalidatesWhenSystemDefaultExplicitInputConnectionOrStreamingChanges() {
        let systemDefault = configuration()
        #expect(systemDefault.canReuse(for: systemDefault, captureDeviceID: nil))
        #expect(!systemDefault.canReuse(for: configuration(defaultUID: "usb"), captureDeviceID: nil))
        #expect(!configuration(defaultUID: nil).canReuse(for: configuration(defaultUID: nil), captureDeviceID: nil))

        let explicit = configuration(input: "usb")
        let requested = configuration(input: "usb", defaultUID: "headset")
        #expect(explicit.canReuse(for: requested, captureDeviceID: "usb"))
        #expect(!explicit.canReuse(for: requested, captureDeviceID: "usb", captureDeviceIsConnected: false))
        #expect(!explicit.canReuse(for: requested, captureDeviceID: "built-in"))
        #expect(!explicit.canReuse(for: configuration(input: "headset"), captureDeviceID: "usb"))
        #expect(!explicit.canReuse(for: configuration(), captureDeviceID: "usb"))

        let streaming = configuration(streaming: true)
        #expect(streaming.canReuse(for: streaming, captureDeviceID: "built-in"))
        #expect(!streaming.canReuse(for: streaming, captureDeviceID: nil))
        #expect(!streaming.canReuse(for: configuration(), captureDeviceID: "built-in"))
        #expect(!configuration().canReuse(for: streaming, captureDeviceID: nil))
    }

    @Test
    func bluetoothAvoidanceCaptureResolutionInvalidatesStandbyWhenTargetChanges() {
        let routed = configuration(defaultUID: "airpods", resolvedCaptureUID: "built-in")
        #expect(routed.canReuse(for: routed, captureDeviceID: "built-in"))
        #expect(!routed.canReuse(for: routed, captureDeviceID: "airpods"))
        #expect(!routed.canReuse(for: routed, captureDeviceID: nil))
        #expect(!routed.canReuse(for: routed, captureDeviceID: "built-in", captureDeviceIsConnected: false))
        #expect(!routed.canReuse(for: configuration(defaultUID: "airpods", resolvedCaptureUID: "usb"), captureDeviceID: "built-in"))
        #expect(!routed.canReuse(for: configuration(defaultUID: "airpods", resolvedCaptureUID: nil), captureDeviceID: "built-in"))
    }

    @Test
    func bluetoothRoutingPrefersWiredThenBuiltInRespectsClamshellAndNeverOverridesExplicitSelection() {
        let airpods = AudioInputCandidate(uid: "airpods", name: "AirPods Pro", transport: .bluetooth)
        let builtIn = AudioInputCandidate(uid: "built-in", name: "MacBook Pro Microphone", transport: .builtIn)
        let usb = AudioInputCandidate(uid: "usb-mic", name: "Shure MV7", transport: .wiredExternal)
        let virtual = AudioInputCandidate(uid: "blackhole", name: "BlackHole 2ch", transport: .other)
        let disconnectedBuiltIn = AudioInputCandidate(uid: "built-in", name: "MacBook Pro Microphone", transport: .builtIn, isConnected: false)

        #expect(AudioInputRouting.preferredNonBluetoothDeviceUID(
            selectedInputID: AudioInputDevice.systemDefaultID, defaultInputTransport: .bluetooth,
            candidates: [airpods, virtual, builtIn], isClamshellClosed: false
        ) == "built-in")
        #expect(AudioInputRouting.preferredNonBluetoothDeviceUID(
            selectedInputID: AudioInputDevice.systemDefaultID, defaultInputTransport: .bluetooth,
            candidates: [airpods, builtIn, usb, virtual], isClamshellClosed: false
        ) == "usb-mic")
        #expect(AudioInputRouting.preferredNonBluetoothDeviceUID(
            selectedInputID: AudioInputDevice.systemDefaultID, defaultInputTransport: .bluetooth,
            candidates: [airpods, virtual], isClamshellClosed: false
        ) == nil)
        #expect(AudioInputRouting.preferredNonBluetoothDeviceUID(
            selectedInputID: AudioInputDevice.systemDefaultID, defaultInputTransport: .bluetooth,
            candidates: [airpods, builtIn], isClamshellClosed: true
        ) == nil)
        #expect(AudioInputRouting.preferredNonBluetoothDeviceUID(
            selectedInputID: AudioInputDevice.systemDefaultID, defaultInputTransport: .bluetooth,
            candidates: [airpods, builtIn, usb], isClamshellClosed: true
        ) == "usb-mic")
        #expect(AudioInputRouting.preferredNonBluetoothDeviceUID(
            selectedInputID: "airpods", defaultInputTransport: .bluetooth,
            candidates: [airpods, builtIn], isClamshellClosed: false
        ) == nil)
        #expect(AudioInputRouting.preferredNonBluetoothDeviceUID(
            selectedInputID: AudioInputDevice.systemDefaultID, defaultInputTransport: .builtIn,
            candidates: [airpods, builtIn], isClamshellClosed: false
        ) == nil)
        #expect(AudioInputRouting.preferredNonBluetoothDeviceUID(
            selectedInputID: AudioInputDevice.systemDefaultID, defaultInputTransport: .bluetooth,
            candidates: [airpods, disconnectedBuiltIn], isClamshellClosed: false
        ) == nil)
    }

    @Test
    func aFailedPreparedSessionGetsAFreshStreamWithoutLeakingItsAudio() async throws {
        var attempts = 0
        let pendingStream = try AudioRecordingStartup.start(streaming: true) { producer in
            let producer = try #require(producer)
            attempts += 1
            if attempts == 1 {
                producer.append([Float](repeating: 1, count: 1600))
                producer.finish(throwing: CancellationError())
                throw PreparedCaptureStartFailure.unavailable
            }
            producer.append([2, 3, 4])
            producer.finish()
        }
        let stream = try #require(pendingStream)

        var samples: [Float] = []
        for try await chunk in stream { samples.append(contentsOf: chunk) }
        #expect(attempts == 2)
        #expect(samples == [2, 3, 4])
    }

    @Test
    func startupRetriesPreparedFailuresOnceAndDoesNotRetryOrdinaryErrors() throws {
        var attempts = 0
        let stream = try AudioRecordingStartup.start(streaming: false) { producer in
            #expect(producer == nil)
            attempts += 1
            if attempts == 1 { throw PreparedCaptureStartFailure.unavailable }
        }
        #expect(attempts == 2)
        #expect(stream == nil)

        attempts = 0
        #expect(throws: TestFailure.unavailable) {
            try AudioRecordingStartup.start(streaming: true) { _ in
                attempts += 1
                throw TestFailure.unavailable
            }
        }
        #expect(attempts == 1)

        attempts = 0
        #expect(throws: PreparedCaptureStartFailure.self) {
            try AudioRecordingStartup.start(streaming: true) { _ in
                attempts += 1
                throw PreparedCaptureStartFailure.unavailable
            }
        }
        #expect(attempts == 2)
    }

    private enum TestFailure: Error, Equatable {
        case unavailable
    }
}
