import Foundation
import Dependencies
import HistoryClient
import ModelDownloadFeature
import Observation
import Shared

@MainActor
@Observable
public final class MenuBarContentViewModel {
    public struct HistoryMenuItem: Identifiable, Sendable {
        public let id: UUID
        public let title: String
    }

    public enum Notice: Equatable, Sendable {
        case problem(String)
        case activity(String)
        case download(Download)
    }

    public struct Download: Equatable, Sendable {
        public var model: ModelOption
        public var fraction: Double?
        public var speed: String?
        public var isPaused: Bool

        public init(model: ModelOption, fraction: Double? = nil, speed: String? = nil, isPaused: Bool = false) {
            self.model = model
            self.fraction = fraction
            self.speed = speed
            self.isPaused = isPaused
        }
    }

    // The hosting view survives orderOut, so the panel reports its visibility explicitly.
    public var isPopupVisible = false

    private let appModel: AppModel
    @ObservationIgnored @Dependency(\.historyClient) private var historyClient
    public private(set) var historyMenuItems: [HistoryMenuItem] = []

    public init(appModel: AppModel) {
        self.appModel = appModel
    }

    public var statusTitle: String { appModel.statusTitle }
    public var iconState: MenuBarIconState { appModel.menuBarIconState }
    public var audioLevel: Double { appModel.currentLevel }
    public var isRecording: Bool {
        if case .recording = appModel.sessionState {
            return true
        }
        return false
    }

    /// Something the menu has to say. A permission that is missing has its own button.
    public var notice: Notice? {
        if case let .error(message) = appModel.sessionState { return .problem(message) }
        if isRecording { return nil }
        if appModel.isProcessing { return .activity("\(appModel.statusTitle)…") }
        if !shouldShowPermissionsSection, let message = appModel.menuTransientMessage { return .problem(message) }
        if appModel.isWarmingModel {
            return .activity("Warming up \(appModel.selectedModelOption?.displayName ?? "model")…")
        }
        return nil
    }

    /// Grows each time the user should learn that Petal cannot hear them.
    public var microphoneReminders: Int { appModel.microphoneReminders }

    /// Stays in the menu during a recording and after an error, because the transfer goes on.
    public var download: Download? {
        let downloads = appModel.modelDownloadViewModel
        guard let model = downloads.downloadingModelOption ?? appModel.selectedModelOption else { return nil }
        return switch downloads.state {
        case .preparing: Download(model: model)
        case let .downloading(progress): Download(model: model, fraction: progress.fraction, speed: progress.speedText)
        case let .paused(progress): Download(model: model, fraction: progress.fraction, isPaused: true)
        case .notDownloaded, .downloaded, .failed: nil
        }
    }

    public var shouldShowPermissionsSection: Bool { needsMicrophonePermission || needsAccessibilityPermission }

    public var needsMicrophonePermission: Bool { !appModel.microphoneAuthorized }
    public var needsAccessibilityPermission: Bool { !appModel.accessibilityAuthorized }

    public var shouldShowHistoryMenu: Bool {
        appModel.historyRetentionMode.keepsHistory
    }

    public var visibleHistoryEntries: [TranscriptHistoryEntry]? {
        guard isPopupVisible, shouldShowHistoryMenu else { return nil }
        return appModel.recentTranscriptHistoryEntries
    }

    public func loadHistoryMenu() async {
        guard let entries = visibleHistoryEntries else { return }
        let contents = await historyClient.entryContents(entries)
        guard !Task.isCancelled, entries == visibleHistoryEntries else { return }
        historyMenuItems = entries.compactMap { entry in
            guard let content = contents[entry.id],
                  let text = entry.cleanupVariant == nil ? content.transcript : content.cleanup
            else { return nil }
            let title = text.replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty else { return nil }
            return HistoryMenuItem(id: entry.id, title: String(title.prefix(112)))
        }
    }

    public func requestMicrophonePermission() {
        Task { await appModel.microphonePermissionButtonTapped() }
    }

    public func requestAccessibilityPermission() {
        appModel.accessibilityPermissionButtonTapped()
    }

    public func copyHistoryEntry(_ entryID: UUID) {
        appModel.copyTranscriptHistoryButtonTapped(entryID)
    }

    public func deleteHistoryEntry(_ entryID: UUID) {
        appModel.deleteTranscriptHistoryButtonTapped(entryID)
    }

    public func audioFilesDropped(_ urls: [URL]) async {
        await appModel.audioFilesDropped(urls)
    }

    public func startRecording() {
        Task { await appModel.startRecordingFromMenu() }
    }

    public func stopRecording() {
        Task { await appModel.handleDeepLink(.stop) }
    }

    public func openSettings() {
        appModel.openSettingsWindow()
    }

    public func openHistory() {
        appModel.openSettingsWindow(tab: .history)
    }

    public var recordingShortcutHint: String? {
        ShortcutAction.dictate.acceptedTrigger(in: appModel.pushToTalkShortcut)?.keyCaps.joined(separator: " ")
    }
}
