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

    public struct Notice: Equatable, Sendable {
        public var text: String
        public var progress: Double?
        public var isProblem: Bool

        public init(text: String, progress: Double? = nil, isProblem: Bool = false) {
            self.text = text
            self.progress = progress
            self.isProblem = isProblem
        }
    }

    public struct DownloadStatus: Equatable {
        public var fraction: Double?
        public var isPaused: Bool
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
        if case let .error(message) = appModel.sessionState { return Notice(text: message, isProblem: true) }
        if isRecording { return nil }
        if let downloadHeadline { return Notice(text: downloadHeadline, progress: downloadStatus?.fraction) }
        if appModel.isProcessing { return Notice(text: "\(appModel.statusTitle)…") }
        if !shouldShowPermissionsSection, let message = appModel.menuTransientMessage {
            return Notice(text: message, isProblem: true)
        }
        if appModel.isWarmingModel {
            return Notice(text: "Warming up \(appModel.selectedModelOption?.displayName ?? "model")…")
        }
        return nil
    }

    /// Grows each time the user should learn that Petal cannot hear them.
    public var microphoneReminders: Int { appModel.microphoneReminders }

    public var downloadStatus: DownloadStatus? {
        switch appModel.modelDownloadViewModel.state {
        case .preparing:
            DownloadStatus(fraction: nil, isPaused: false)
        case let .downloading(progress):
            DownloadStatus(fraction: progress.fraction, isPaused: false)
        case let .paused(progress):
            DownloadStatus(fraction: progress.fraction, isPaused: true)
        case .notDownloaded, .downloaded, .failed:
            nil
        }
    }

    private var downloadHeadline: String? {
        guard let downloadStatus else { return nil }
        let downloads = appModel.modelDownloadViewModel
        let name = (downloads.downloadingModelOption ?? appModel.selectedModelOption)?.displayName ?? "model"
        guard let fraction = downloadStatus.fraction else { return "Preparing \(name)…" }
        let percent = fraction.formatted(.percent.precision(.fractionLength(0)))
        if downloadStatus.isPaused { return "Download paused at \(percent)" }
        if let speed = downloads.state.progress?.speedText {
            return "Downloading \(name), \(percent) at \(speed)"
        }
        return "Downloading \(name), \(percent)"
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
