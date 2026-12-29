import AudioClient
import CloudCleanupFeature
import Dependencies
import Foundation
import FoundationModelClient
import HistoryClient
import LogClient
import ModelDownloadFeature
import Observation
import PasteClient
import PermissionsClient
import RouterFeature
import Shared
import ShortcutClient
import SwiftNavigation

@MainActor
@Observable
public final class SettingsViewModel {
    public enum DownloadState: Equatable {
        case ready
        case needsDownload
        case queued
        case deleting
        case preparing
        case downloading(ModelDownloadState.Progress)
        case paused(ModelDownloadState.Progress)
        case failed(String)
    }

    @ObservationIgnored @Shared(.trimSilenceEnabled) public var trimSilenceEnabled
    @ObservationIgnored @Shared(.autoSpeedEnabled) public var autoSpeedEnabled
    @ObservationIgnored @Shared(.floatingCapsuleBackgroundStyle) public var floatingCapsuleBackgroundStyle: FloatingCapsuleBackgroundStyle
    @ObservationIgnored @Shared(.compressHistoryAudio) public var compressHistoryAudio
    @ObservationIgnored @Shared(.cleanupMinimumWords) public var cleanupMinimumWords: CleanupMinimumWords
    @ObservationIgnored @Shared(.cleanupModel) public var cleanupModel: CleanupModel
    @ObservationIgnored @Shared(.lastCleanupModel) private var lastCleanupModel: CleanupModel
    @ObservationIgnored @Shared(.logsEnabled) public var logsEnabled
    @ObservationIgnored @Shared(.shareUsageData) public var shareUsageData
    @ObservationIgnored @Shared(.fileTranscriptionModelID) private var fileTranscriptionModelID
    @ObservationIgnored @Shared(.spokenLanguageCode) private var spokenLanguageCode
    @ObservationIgnored @Shared(.restoreClipboardAfterPaste) public var restoreClipboardAfterPaste
    @ObservationIgnored @Shared(.showLiveTranscript) public var showLiveTranscript
    @ObservationIgnored @Shared(.duckSystemAudioDuringRecording) public var duckSystemAudioDuringRecording
    @ObservationIgnored @Shared(.pushToTalkThreshold) public var pushToTalkThreshold: PushToTalkThreshold
    @ObservationIgnored @Shared(.shortcutActivation) public var shortcutActivation: ShortcutActivation
    @ObservationIgnored @Shared(.pushToTalkShortcut) private var pushToTalkShortcut: ShortcutSetting
    @ObservationIgnored @Shared(.selectedAudioInputDeviceID) private var selectedAudioInputDeviceID
    public var microphoneAuthorized: Bool { appModel.microphoneAuthorized }
    public var accessibilityAuthorized: Bool { appModel.accessibilityAuthorized }
    public private(set) var permissionMessage: String?
    private var launchAtLoginState: LaunchAtLoginState = .disabled
    public private(set) var launchAtLoginMessage: String?
    public var launchAtLoginEnabled: Bool { launchAtLoginState != .disabled }
    public private(set) var audioInputDevices: [AudioInputDevice] = [.systemDefault]

    public private(set) var selectedModelID: String {
        get { downloadModel.selectedModelID }
        set {
            appModel.selectedModelID = newValue
        }
    }

    public var selectedAudioInput: AudioInputDevice {
        get { audioInputDevices.first { $0.id == selectedAudioInputDeviceID } ?? .systemDefault }
        set {
            $selectedAudioInputDeviceID.withLock { $0 = newValue.id }
            appModel.prepareAudioCapture()
        }
    }

    public var isWarmingModel: Bool {
        appModel.isWarmingModel
    }

    public var logFileURL: URL? { logClient.logFileURL() }

    public var shortcut: ShortcutSetting {
        get { pushToTalkShortcut }
        set {
            $pushToTalkShortcut.withLock { $0 = newValue }
            appModel.shortcutRecorded()
        }
    }

    public func suspendShortcuts() -> ShortcutSuspension {
        appModel.suspendShortcuts()
    }

    public var shortcutNeedsAccessibility: Bool {
        guard !accessibilityAuthorized, case .eventTap? = ShortcutAction.dictate.acceptedTrigger(in: pushToTalkShortcut)?.route else { return false }
        return true
    }

    public var shortcutDescription: String {
        if case .on(.doubleTap) = pushToTalkShortcut {
            "Press the same key twice quickly to activate."
        } else {
            "Press this shortcut to start dictating."
        }
    }

    public var showsHoldDuration: Bool { shortcutActivation == .holdOrToggle }

    public var appleIntelligenceAvailable: Bool {
        foundationModelClient.isAvailable()
    }

    public var routerNotice: RouterNotice? {
        switch cleanupModel {
        case .off: return router.routeCleanupModels.isEmpty ? .cleanupOff : nil
        case .petalW1: return .petalW1
        case .appleIntelligence, .cloud: return nil
        }
    }

    public var showsCloudCleanupSetup: Bool {
        cleanupModel == .cloud || router.routeCleanupModels.contains(.cloud)
    }

    public var unreadyRouteCleanupModel: CleanupModel? {
        guard let model = router.selectedCleanupModel, !appModel.isCleanupModelReady(model) else { return nil }
        return model
    }

    public var readyCleanupModels: Set<CleanupModel> {
        Set(CleanupModel.allCases.filter(appModel.isCleanupModelReady))
    }

    public func historyCleanupModel(for entry: TranscriptHistoryEntry) -> CleanupModel {
        router.routes.route(for: entry.app)?.cleanupModel ?? cleanupModel
    }

    public var cloudCleanupDetail: String? {
        guard cloudCleanup.isConfigured else { return nil }
        return cloudCleanup.selectedModel.title
    }

    public var visibleModelOptions: [ModelOption] {
        let options = ModelOption.allCases
        var seen: Set<ModelProvider> = []
        let providers = options.map(\.provider).filter { seen.insert($0).inserted }
        return providers.flatMap { provider in options.filter { $0.provider == provider } }
    }

    public var selectedTab: SettingsTab = .general
    public var destination: Destination?
    public var historySearchText = ""
    public let historyPlayback: HistoryPlaybackModel
    public let downloadModel: ModelDownloadModel
    public let cleanupDownload: LocalCleanupDownloadModel
    public let history: HistoryLibraryModel
    public let dictionary: DictionaryModel
    public private(set) var reprocessingHistoryEntryID: UUID?
    public let cloudCleanup: CloudCleanupModel
    public let router: RouterModel
    private let appModel: AppModel
    @ObservationIgnored @Dependency(\.permissionsClient) private var permissionsClient
    @ObservationIgnored @Dependency(\.audioClient) private var audioClient
    @ObservationIgnored @Dependency(\.pasteClient) private var pasteClient
    @ObservationIgnored @Dependency(\.foundationModelClient) private var foundationModelClient
    @ObservationIgnored @Dependency(\.historyClient) private var historyClient
    @ObservationIgnored @Dependency(\.logClient) private var logClient

    public init(appModel: AppModel) {
        downloadModel = appModel.modelDownloadViewModel
        cleanupDownload = appModel.cleanupDownload
        history = withDependencies(from: appModel) { HistoryLibraryModel() }
        dictionary = withDependencies(from: appModel) { DictionaryModel() }
        historyPlayback = withDependencies(from: appModel) { HistoryPlaybackModel() }
        cloudCleanup = appModel.cloudCleanup
        router = appModel.router
        self.appModel = appModel
    }

    /// Turns cleanup off, or back on with the model that was on before.
    public func routerTapped() async {
        guard cleanupModel == .off else { return await cleanupModelTapped(.off) }
        let ready = readyCleanupModels
        guard let model = [lastCleanupModel, .petalW1, .appleIntelligence, .cloud].first(where: ready.contains) else {
            selectedTab = .intelligence
            return
        }
        await cleanupModelTapped(model)
    }

    public func cleanupModelTapped(_ model: CleanupModel) async {
        if model == .off, cleanupModel != .off {
            $lastCleanupModel.withLock { $0 = cleanupModel }
        }
        $cleanupModel.withLock { $0 = model }
        appModel.cleanupModelDidChange()
        if model.isLocal {
            await cleanupDownload.downloadButtonTapped()
        }
    }

    public func refreshPermissions() async {
        await appModel.refreshPermissionStatusAsync()
        launchAtLoginState = await permissionsClient.launchAtLoginState()
    }

    public func launchAtLoginToggled(_ enabled: Bool) async {
        launchAtLoginMessage = nil
        do {
            launchAtLoginState = try await permissionsClient.setLaunchAtLogin(enabled)
            if launchAtLoginState == .requiresApproval {
                launchAtLoginMessage = "Allow Petal in System Settings > General > Login Items."
                await permissionsClient.openLoginItemsSettings()
            }
        } catch {
            launchAtLoginState = await permissionsClient.launchAtLoginState()
            launchAtLoginMessage = "Petal could not change the login item. Move Petal to the Applications folder and try again."
            logClient.error("Settings", "Launch at login change failed: \(error.localizedDescription)")
        }
    }

    public func refreshAudioInputDevices() async {
        let devices = await audioClient.availableInputDevices()
        guard !devices.isEmpty else { return }
        audioInputDevices = devices

        if !devices.contains(where: { $0.id == selectedAudioInputDeviceID }) {
            selectedAudioInput = .systemDefault
        }
    }

    public func reprocessHistoryEntry(_ entry: TranscriptHistoryEntry, cleansUp: Bool) async {
        guard historyClient.historyAudioURL(entry.audioRelativePath) != nil else {
            permissionMessage = "The original recording is no longer available."
            return
        }
        guard reprocessingHistoryEntryID == nil else { return }
        reprocessingHistoryEntryID = entry.id
        defer { reprocessingHistoryEntryID = nil }
        await appModel.reprocessTranscriptHistoryButtonTapped(entry.id, cleansUp: cleansUp)
    }

    public func grantMicrophonePermissionButtonTapped() async {
        await appModel.microphonePermissionButtonTapped()
        if !microphoneAuthorized {
            permissionMessage = "Open System Settings to grant microphone access."
        }
    }

    public func grantAccessibilityPermissionButtonTapped() async {
        await appModel.requestAccessibilityPermission()
        if !accessibilityAuthorized {
            permissionMessage = "Open System Settings to grant accessibility access."
        }
    }

    public var canStartDownload: Bool {
        !downloadModel.state.isActive && !downloadModel.state.isPaused
    }

    public func modelOptionTapped(_ option: ModelOption) async {
        guard !downloadModel.isDeletingModel(option), selectedModelID != option.rawValue else { return }
        if downloadModel.isModelDownloaded(option) {
            selectedModelID = option.rawValue
        } else {
            ensureReadySelectedModel(excluding: option)
            logClient.debug("Settings", "Download requested: \(option.rawValue), \(canStartDownload ? "starts now" : "waits")")
            if canStartDownload {
                await downloadModel.downloadModel(option)
            } else if downloadModel.downloadingModelOption != option {
                downloadModel.toggleQueued(option)
            }
        }
    }

    public func downloadState(for option: ModelOption) -> DownloadState {
        guard option.requiresDownload else { return .ready }
        guard !downloadModel.isDeletingModel(option) else { return .deleting }

        let state = downloadModel.state
        if downloadModel.downloadingModelOption == option {
            switch state {
            case .downloaded: return .ready
            case .notDownloaded: break
            case .preparing: return .preparing
            case let .downloading(progress): return .downloading(progress)
            case let .paused(progress): return .paused(progress)
            case let .failed(message): return .failed(message)
            }
        }

        if downloadModel.queuedModelOptions.contains(option) { return .queued }
        return downloadModel.isModelDownloaded(option) ? .ready : .needsDownload
    }

    public var dictationModel: ModelOption? {
        get { ModelOption(rawValue: selectedModelID) }
        set {
            guard let newValue, downloadModel.isModelDownloaded(newValue) else { return }
            selectedModelID = newValue.rawValue
        }
    }

    public var fileTranscriptionModel: ModelOption? {
        get { appModel.fileTranscriptionModelOverride }
        set { $fileTranscriptionModelID.withLock { $0 = newValue?.rawValue ?? "" } }
    }

    public var downloadedModelOptions: [ModelOption] {
        ModelOption.allCases.filter { downloadModel.isModelDownloaded($0) }
    }

    public var spokenLanguage: SpokenLanguage? {
        guard let language = SpokenLanguage(rawValue: spokenLanguageCode),
              spokenLanguageOptions.contains(language) else { return nil }
        return language
    }

    private var spokenLanguageModels: [ModelOption] {
        [dictationModel, fileTranscriptionModel].compactMap { $0 }.filter {
            $0.supportsSpokenLanguageChoice && downloadModel.isModelDownloaded($0)
        }
    }

    public var spokenLanguageOptions: [SpokenLanguage] {
        let available = Set(spokenLanguageModels.flatMap(\.spokenLanguages))
        return SpokenLanguage.allCases.filter(available.contains)
    }

    public var offersSpokenLanguageChoice: Bool {
        !spokenLanguageModels.isEmpty
    }

    public var spokenLanguageDescription: String {
        let models = spokenLanguageModels
        let followsSystem = models.filter { $0.provider == .telegram || $0.provider == .cohere }
        if followsSystem.isEmpty {
            return "Automatic detects the language from your audio."
        }
        if let system = followsSystem.first, let detector = models.first(where: { !followsSystem.contains($0) }) {
            return "On Automatic, \(system.descriptor.shortName) follows your Mac’s language settings. \(detector.descriptor.shortName) detects the language from audio."
        }
        if let model = followsSystem.first, followsSystem.count == 1 {
            return "Automatic uses \(model.preferredSpokenLanguage().name) based on your Mac’s language settings."
        }
        return "Automatic uses the first language each model supports in your Mac’s language settings."
    }

    public func spokenLanguagePicked(_ language: SpokenLanguage?) {
        $spokenLanguageCode.withLock { $0 = language?.rawValue ?? "" }
    }

    public func deleteDownloadedModel(_ option: ModelOption) async {
        if selectedModelID == option.rawValue {
            ensureReadySelectedModel(excluding: option)
        }

        await downloadModel.deleteModel(option)
        if fileTranscriptionModelID == option.rawValue {
            $fileTranscriptionModelID.withLock { $0 = "" }
        }
        appModel.refreshModelCatalog()
    }

    private func ensureReadySelectedModel(excluding excludedOption: ModelOption) {
        if let selectedOption = ModelOption(rawValue: selectedModelID),
           selectedOption != excludedOption,
           downloadModel.isModelDownloaded(selectedOption)
        {
            return
        }

        let alternatives = ModelOption.allCases.filter { $0 != excludedOption }
        if let fallback = alternatives.first(where: downloadModel.isModelDownloaded) ?? alternatives.first {
            selectedModelID = fallback.rawValue
        }
    }

    public func copyButtonTapped(_ text: String) {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        pasteClient.copy(text)
    }

    public func deleteHistoryEntry(_ entry: TranscriptHistoryEntry) {
        historyPlayback.historyEntryDeleted(entry.id)
        appModel.deleteTranscriptHistoryButtonTapped(entry.id)
    }

    public func selectAllHistoryPressed() {
        history.selectAll(matching: historySearchText)
    }

    public func copySelectedHistoryButtonTapped() {
        copyButtonTapped(history.selectedText)
    }

    public func deleteSelectedHistoryButtonTapped() {
        guard let selection = history.selection, !selection.isEmpty else { return }
        destination = .alert(.deleteRecordings(selection))
    }

    func deleteRecordings(_ entryIDs: Set<UUID>) async {
        entryIDs.forEach(historyPlayback.historyEntryDeleted)
        history.endSelection()
        await history.deleteEntries(entryIDs)
    }

    public func pasteLastTranscriptionShortcutRecorded() {
        appModel.shortcutRecorded()
    }

    public func showLiveTranscriptToggled(_ isOn: Bool) {
        $showLiveTranscript.withLock { $0 = isOn }
        guard !isOn else { return }
        Task { await appModel.hideLiveTranscript() }
    }
}
