import Foundation
import Sharing

public extension SharedKey where Self == AppStorageKey<Bool>.Default {
    static var hasCompletedSetup: Self {
        Self[.appStorage("has_completed_setup"), default: false]
    }

    static var trimSilenceEnabled: Self {
        Self[.appStorage("trim_silence_enabled"), default: false]
    }

    static var autoSpeedEnabled: Self {
        Self[.appStorage("auto_speed_enabled"), default: false]
    }

    static var compressHistoryAudio: Self {
        Self[.appStorage("compress_history_audio"), default: true]
    }

    static var logsEnabled: Self {
        Self[.appStorage("logs_enabled"), default: false]
    }

    static var showLiveTranscript: Self {
        Self[.appStorage("show_live_transcript"), default: true]
    }

    static var restoreClipboardAfterPaste: Self {
        Self[.appStorage("restore_clipboard_after_paste"), default: true]
    }

    static var duckSystemAudioDuringRecording: Self {
        Self[.appStorage("duck_system_audio_during_recording"), default: false]
    }

    static var shareUsageData: Self {
        Self[.appStorage("share_usage_data"), default: true]
    }

    static var hasRecordedInstall: Self {
        Self[.appStorage("analytics_install_recorded"), default: false]
    }
}

public extension SharedKey where Self == AppStorageKey<String>.Default {
    static var selectedModelID: Self {
        Self[.appStorage("selected_model_id"), default: ModelOption.defaultOption.rawValue]
    }

    /// Empty means audio files use the dictation model.
    static var fileTranscriptionModelID: Self {
        Self[.appStorage("file_transcription_model_id"), default: ""]
    }

    /// Empty uses the model’s default, which can follow the Mac’s preferred languages.
    static var spokenLanguageCode: Self {
        Self[.appStorage("spoken_language_code"), default: ""]
    }

    static var selectedAudioInputDeviceID: Self {
        Self[.appStorage("selected_audio_input_device_id"), default: AudioInputDevice.systemDefaultID]
    }

    static var smartPrompt: Self {
        Self[.appStorage("smart_prompt"), default: TranscriptionMode.defaultSmartPrompt]
    }

    static var analyticsInstallID: Self {
        Self[.appStorage("analytics_install_id"), default: ""]
    }
}

public extension SharedKey where Self == AppStorageKey<TranscriptionMode>.Default {
    static var transcriptionMode: Self {
        Self[.appStorage("transcription_mode"), default: .verbatim]
    }
}

public extension SharedKey where Self == AppStorageKey<CleanupModel>.Default {
    static var cleanupModel: Self {
        Self[.appStorage("cleanup_model"), default: CleanupModel.legacyDefault]
    }
}

/// The model that was on before cleanup was turned off, or `off` when there was none.
public extension SharedKey where Self == AppStorageKey<CleanupModel>.Default {
    static var lastCleanupModel: Self {
        Self[.appStorage("last_cleanup_model"), default: .off]
    }
}

public extension SharedKey where Self == AppStorageKey<CleanupMinimumWords>.Default {
    static var cleanupMinimumWords: Self {
        Self[.appStorage("cleanup_minimum_words"), default: .three]
    }
}

public extension SharedKey where Self == AppStorageKey<PushToTalkThreshold>.Default {
    static var pushToTalkThreshold: Self {
        Self[.appStorage("push_to_talk_threshold"), default: .long]
    }
}

public extension SharedKey where Self == AppStorageKey<ShortcutActivation>.Default {
    static var shortcutActivation: Self {
        Self[.appStorage("shortcut_activation"), default: .holdOrToggle]
    }
}

public extension SharedKey where Self == AppStorageKey<HistoryRetentionMode>.Default {
    static var historyRetentionMode: Self {
        Self[.appStorage("history_retention_mode"), default: .both]
    }
}

public extension SharedKey where Self == AppStorageKey<FloatingCapsuleBackgroundStyle>.Default {
    static var floatingCapsuleBackgroundStyle: Self {
        Self[.appStorage("floating_capsule_background_style"), default: .future]
    }
}

public extension SharedKey where Self == AppStorageKey<ShortcutSetting>.Default {
    static var pushToTalkShortcut: Self {
        Self[.appStorage("push_to_talk_shortcut"), default: ShortcutSetting.legacyPushToTalk]
    }
}

public extension SharedKey where Self == FileStorageKey<[TranscriptHistoryDay]>.Default {
    static var transcriptHistoryDays: Self {
        Self[
            .fileStorage(
                PetalPaths.history
                    .appending(component: "history.json")
            ),
            default: []
        ]
    }
}

public extension SharedKey where Self == AppStorageKey<CloudProvider>.Default {
    static var cloudProvider: Self {
        Self[.appStorage("cloud_provider"), default: .openAI]
    }
}

public extension SharedKey where Self == AppStorageKey<CloudModel.ID>.Default {
    static func cloudModel(_ provider: CloudProvider) -> Self {
        Self[.appStorage("cloud_model_\(provider.rawValue)"), default: provider.defaultModel]
    }
}

public extension SharedKey where Self == AppStorageKey<String>.Default {
    static var cloudCustomBaseURL: Self {
        Self[.appStorage("cloud_custom_base_url"), default: ""]
    }

    static var cloudSystemPrompt: Self {
        Self[.appStorage("cloud_system_prompt"), default: CloudPromptPreset.cleanUp.prompt]
    }
}

public extension SharedKey where Self == AppStorageKey<Bool>.Default {
    static var cloudDateTimeToolEnabled: Self {
        Self[.appStorage("cloud_date_time_tool_enabled"), default: false]
    }

    static var cloudWebSearchEnabled: Self {
        Self[.appStorage("cloud_web_search_enabled"), default: false]
    }

    static var cloudClipboardToolEnabled: Self {
        Self[.appStorage("cloud_clipboard_tool_enabled"), default: false]
    }

    static var cloudSelectedTextToolEnabled: Self {
        Self[.appStorage("cloud_selected_text_tool_enabled"), default: false]
    }

    static var cloudScreenToolEnabled: Self {
        Self[.appStorage("cloud_screen_tool_enabled"), default: false]
    }
}

public extension SharedKey where Self == FileStorageKey<IdentifiedArrayOf<ModelCatalogEntry>>.Default {
    static var modelCatalog: Self {
        Self[
            .fileStorage(
                PetalPaths.documents
                    .appending(component: "model-catalog.json")
            ),
            default: []
        ]
    }
}

public extension SharedKey where Self == FileStorageKey<IdentifiedArrayOf<CleanupRoute>>.Default {
    static var cleanupRoutes: Self {
        Self[
            .fileStorage(
                PetalPaths.documents
                    .appending(component: "cleanup-routes.json")
            ),
            default: []
        ]
    }
}

public extension SharedKey where Self == AppStorageKey<CleanupRoute.Action>.Default {
    static var cleanupFallbackAction: Self {
        Self[.appStorage("cleanup_fallback_action"), default: .cleanUp]
    }
}
