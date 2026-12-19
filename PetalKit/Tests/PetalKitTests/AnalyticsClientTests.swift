import Dependencies
import DependenciesTestSupport
import Foundation
import Shared
import Sharing
import Testing
@testable import AnalyticsClient

@Suite(.dependencies { $0.defaultAppStorage = .inMemory })
struct AnalyticsClientTests {
    private let requests = LockIsolated<[URLRequest]>([])
    private let context = AnalyticsContext(appVersion: "1.0", appBuild: "1", macOSVersion: "26.2", architecture: "arm64")

    @Test
    func `turning off usage sharing stops every event`() {
        let client = AnalyticsClient.posthog(token: "phc_test", context: context) { [requests] request in
            requests.withValue { $0.append(request) }
        }
        @Shared(.shareUsageData) var shareUsageData
        $shareUsageData.withLock { $0 = false }

        for event in Self.allEvents { client.track(event) }

        #expect(requests.value.isEmpty)
        @Shared(.analyticsInstallID) var installID
        #expect(installID.isEmpty)
    }

    @Test
    func `events carry only the allowed properties`() throws {
        let client = AnalyticsClient.posthog(token: "phc_test", context: context) { [requests] request in
            requests.withValue { $0.append(request) }
        }

        for event in Self.allEvents { client.track(event) }

        let allowed: Set<String> = [
            "app_version", "app_build", "macos_version", "architecture", "$process_person_profile",
            "onboarding_completed", "speech_model_id", "cleanup_mode", "input_kind", "trigger",
            "duration_s", "outcome", "model_id", "audio_duration_s", "transcription_ms",
        ]
        let bodies = try requests.value.map { request in
            let body = try #require(request.httpBody)
            return try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        }
        #expect(bodies.count == Self.allEvents.count)
        let distinctIDs = Set(bodies.compactMap { $0["distinct_id"] as? String })
        #expect(distinctIDs.count == 1)
        for body in bodies {
            #expect(Set(body.keys) == ["api_key", "distinct_id", "event", "properties"])
            let properties = try #require(body["properties"] as? [String: Any])
            #expect(Set(properties.keys).isSubset(of: allowed))
        }
    }

    private static let allEvents: [AnalyticsEvent] = [
        .appInstalled,
        .appOpened(onboardingCompleted: true, speechModelID: "parakeet", cleanupMode: .cloud),
        .recordingStarted(inputKind: .bluetooth, trigger: .shortcut),
        .recordingStopped(durationSeconds: 3.21, outcome: .transcribed),
        .transcriptionCompleted(
            modelID: "parakeet", audioDurationSeconds: 3.2, transcriptionMilliseconds: 410, cleanupMode: .petalW1
        ),
    ]
}
