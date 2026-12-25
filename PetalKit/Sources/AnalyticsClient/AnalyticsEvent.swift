import Shared

public enum AnalyticsEvent: Equatable, Sendable {
    public enum RecordingTrigger: String, Sendable {
        case shortcut
        case deepLink = "deep_link"
        case menu
    }

    public enum RecordingOutcome: String, Sendable {
        case cancelled
        case transcribed
    }

    case appInstalled
    case appOpened(onboardingCompleted: Bool, speechModelID: String, cleanupMode: CleanupModel)
    case recordingStarted(inputKind: AudioInputKind, trigger: RecordingTrigger)
    case recordingStopped(durationSeconds: Double, outcome: RecordingOutcome)
    case transcriptionCompleted(
        modelID: String, audioDurationSeconds: Double, transcriptionMilliseconds: Int, cleanupMode: CleanupModel
    )

    var name: String {
        switch self {
        case .appInstalled: "app_installed"
        case .appOpened: "app_opened"
        case .recordingStarted: "recording_started"
        case .recordingStopped: "recording_stopped"
        case .transcriptionCompleted: "transcription_completed"
        }
    }

    var properties: [String: Any] {
        switch self {
        case .appInstalled:
            [:]
        case let .appOpened(onboardingCompleted, speechModelID, cleanupMode):
            [
                "onboarding_completed": onboardingCompleted,
                "speech_model_id": speechModelID,
                "cleanup_mode": cleanupMode.analyticsValue,
            ]
        case let .recordingStarted(inputKind, trigger):
            ["input_kind": inputKind.rawValue, "trigger": trigger.rawValue]
        case let .recordingStopped(durationSeconds, outcome):
            ["duration_s": Self.rounded(durationSeconds), "outcome": outcome.rawValue]
        case let .transcriptionCompleted(modelID, audioDurationSeconds, transcriptionMilliseconds, cleanupMode):
            [
                "model_id": modelID,
                "audio_duration_s": Self.rounded(audioDurationSeconds),
                "transcription_ms": transcriptionMilliseconds,
                "cleanup_mode": cleanupMode.analyticsValue,
            ]
        }
    }

    private static func rounded(_ seconds: Double) -> Double {
        (seconds * 10).rounded() / 10
    }
}

extension CleanupModel {
    var analyticsValue: String {
        switch self {
        case .off: "off"
        case .petalW1: "petal_w1"
        case .appleIntelligence: "apple_intelligence"
        case .cloud: "cloud"
        }
    }
}
