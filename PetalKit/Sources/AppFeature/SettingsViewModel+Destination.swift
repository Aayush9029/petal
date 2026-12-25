import CasePaths
import Foundation
import Shared
import SwiftNavigation

extension SettingsViewModel {
    @CasePathable
    public enum Destination: Equatable {
        case alert(AlertState<Alert>)
    }

    public enum Alert: Equatable, Sendable {
        case deleteAllHistory
        case deleteCleanupModel
        case deleteHistoryMedia
        case deleteRecordings(Set<UUID>)
        case deleteSpeechModel(ModelOption)
    }

    public func openRouterButtonTapped() {
        selectedTab = .router
    }

    public func openIntelligenceButtonTapped() {
        selectedTab = .intelligence
    }

    public func deleteSpeechModelButtonTapped(_ option: ModelOption) {
        destination = .alert(.deleteSpeechModel(option))
    }

    public func deleteCleanupModelButtonTapped(_ model: CleanupModel) {
        destination = .alert(.deleteCleanupModel(model))
    }

    public func deleteHistoryMediaButtonTapped() {
        destination = .alert(.deleteHistoryMedia)
    }

    public func deleteAllHistoryButtonTapped() {
        destination = .alert(.deleteAllHistory)
    }

    public func alertButtonTapped(_ action: Alert?) async {
        switch action {
        case .deleteAllHistory: await history.deleteAllHistory()
        case .deleteCleanupModel: await cleanupDownload.deleteButtonTapped()
        case .deleteHistoryMedia: await history.deleteMediaOnly()
        case let .deleteRecordings(entryIDs): await deleteRecordings(entryIDs)
        case let .deleteSpeechModel(option): await deleteDownloadedModel(option)
        case nil: break
        }
    }
}

extension AlertState where Action == SettingsViewModel.Alert {
    static let deleteAllHistory = Self {
        TextState("Delete All History & Media")
    } actions: {
        ButtonState(role: .destructive, action: .deleteAllHistory) { TextState("Delete All") }
        ButtonState(role: .cancel) { TextState("Cancel") }
    } message: {
        TextState("This permanently deletes all transcription history, audio, and transcript files.")
    }

    static let deleteHistoryMedia = Self {
        TextState("Delete Media Only")
    } actions: {
        ButtonState(role: .destructive, action: .deleteHistoryMedia) { TextState("Delete Media") }
        ButtonState(role: .cancel) { TextState("Cancel") }
    } message: {
        TextState("This deletes saved audio files but keeps transcription history.")
    }

    static func deleteRecordings(_ entryIDs: Set<UUID>) -> Self {
        Self {
            TextState(entryIDs.count == 1 ? "Delete 1 Recording?" : "Delete \(entryIDs.count) Recordings?")
        } actions: {
            ButtonState(role: .destructive, action: .deleteRecordings(entryIDs)) { TextState("Delete") }
            ButtonState(role: .cancel) { TextState("Cancel") }
        } message: {
            TextState("This permanently deletes the audio and the transcripts.")
        }
    }

    static func deleteCleanupModel(_ model: CleanupModel) -> Self {
        Self {
            TextState("Delete \(model.displayName)?")
        } actions: {
            ButtonState(role: .destructive, action: .deleteCleanupModel) { TextState("Delete") }
            ButtonState(role: .cancel) { TextState("Cancel") }
        } message: {
            TextState("Cleanup turns off until you download \(model.displayName) again.")
        }
    }

    static func deleteSpeechModel(_ option: ModelOption) -> Self {
        Self {
            TextState("Delete Download")
        } actions: {
            ButtonState(role: .destructive, action: .deleteSpeechModel(option)) { TextState("Delete") }
            ButtonState(role: .cancel) { TextState("Cancel") }
        } message: {
            TextState("Remove \(option.displayName) from this Mac? You can download it again later.")
        }
    }
}
