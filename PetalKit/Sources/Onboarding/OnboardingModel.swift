import Dependencies
import Foundation
import FoundationModelClient
import ModelDownloadFeature
import Observation
import PermissionsClient
import Shared
import ShortcutClient
import SoundClient

@MainActor
@Observable
public final class OnboardingModel {
    public enum Page: Int, CaseIterable, Sendable {
        case welcome
        case shortcut
        case permissions
        case historyRetention
        case model
        case cleanup
        case ready
    }

    public var currentPage: Page {
        didSet {
            lastPageTransitionDate = now
            lastError = nil
        }
    }

    public var pageOrder: [Page] {
        var pages: [Page] = [
            .welcome,
            .shortcut,
            .permissions,
            .historyRetention,
            .model,
        ]
        if shouldShowCleanupPage {
            pages.append(.cleanup)
        }
        pages.append(.ready)
        return pages
    }

    public var nextPage: Page? {
        guard let currentIndex = pageOrder.firstIndex(of: currentPage),
              pageOrder.indices.contains(currentIndex + 1)
        else { return nil }
        return pageOrder[currentIndex + 1]
    }

    public var previousPage: Page? {
        guard let currentIndex = pageOrder.firstIndex(of: currentPage),
              pageOrder.indices.contains(currentIndex - 1)
        else { return nil }
        return pageOrder[currentIndex - 1]
    }

    public func moveBack() {
        guard let previousPage else { return }
        currentPage = previousPage
    }

    public var showBack: Bool {
        guard previousPage != nil else { return false }
        switch currentPage {
        case .model: return !(modelDownloadViewModel.state.isActive || modelDownloadViewModel.state.isPaused)
        case .cleanup: return !cleanupDownload.state.isActive
        default: return true
        }
    }

    public var currentPrimaryTitle: String {
        currentPage == .ready ? "Start Using Petal" : "Continue"
    }

    public var primaryDisabled: Bool {
        switch currentPage {
        case .welcome, .historyRetention, .ready: false
        case .shortcut: shortcutTrigger == nil
        case .permissions: !permissionsGranted
        case .model: !isSelectedModelReady
        case .cleanup: pendingCleanupDownload
        }
    }

    public var isSelectedModelReady: Bool {
        guard let selectedModelOption else { return false }
        return !selectedModelOption.requiresDownload || modelDownloadViewModel.state.isDownloaded
    }

    public func primaryActionTapped() async {
        if let last = lastPageTransitionDate, now.timeIntervalSince(last) < 0.35 {
            return
        }

        guard !primaryDisabled else { return }
        if let nextPage {
            currentPage = nextPage
        } else {
            completeSetup()
        }
    }

    public let modelDownloadViewModel: ModelDownloadModel
    public let cleanupDownload: LocalCleanupDownloadModel

    public var selectedModelID: String {
        get { modelDownloadViewModel.selectedModelID }
        set { modelDownloadViewModel.$selectedModelID.withLock { $0 = newValue } }
    }

    public var microphonePermissionState: MicrophonePermissionState = .notDetermined
    public var microphoneAuthorized: Bool { microphonePermissionState == .authorized }
    public var accessibilityAuthorized = false
    public var permissionsGranted: Bool { microphoneAuthorized && accessibilityAuthorized }
    @ObservationIgnored @Shared(.historyRetentionMode) public var historyRetentionMode: HistoryRetentionMode
    @ObservationIgnored @Shared(.cleanupModel) public var cleanupModel: CleanupModel
    public var lastError: String?

    public var onCompleted: (@MainActor () -> Void)?
    public var onMinimize: (@MainActor () -> Void)?
    public var onShortcutRecorded: (@MainActor () -> Void)?
    public var suspendShortcuts: (@MainActor () -> ShortcutSuspension?)?

    @ObservationIgnored @Dependency(\.permissionsClient) private var permissionsClient
    @ObservationIgnored @Dependency(\.foundationModelClient) private var foundationModelClient
    @ObservationIgnored @Dependency(\.continuousClock) private var clock

    @ObservationIgnored @Shared(.hasCompletedSetup) private var hasCompletedSetup

    @ObservationIgnored @Dependency(\.soundClient) private var soundClient
    @ObservationIgnored @Shared(.pushToTalkShortcut) private var pushToTalkShortcut: ShortcutSetting
    @ObservationIgnored @Dependency(\.date.now) private var now
    @ObservationIgnored private var lastPageTransitionDate: Date?
    @ObservationIgnored private var didSuggestModel = false
    @ObservationIgnored private let isPreviewMode: Bool

    public init(
        initialPage: Page = .welcome,
        downloadViewModel: ModelDownloadModel? = nil,
        cleanupDownload: LocalCleanupDownloadModel = LocalCleanupDownloadModel(),
        isPreviewMode: Bool = false
    ) {
        self.currentPage = initialPage
        self.isPreviewMode = isPreviewMode
        modelDownloadViewModel = downloadViewModel ?? ModelDownloadModel()
        self.cleanupDownload = cleanupDownload

        if isPreviewMode {
            $historyRetentionMode.withLock { $0 = .both }
            microphonePermissionState = .authorized
            accessibilityAuthorized = true
        }
    }

    public var selectedModelOption: ModelOption? {
        modelDownloadViewModel.selectedModelOption
    }

    public var suggestedModels: [ModelOption] {
        let suggested = ModelOption.suggested
        guard let selectedModelOption, !suggested.contains(selectedModelOption) else { return suggested }
        return suggested + [selectedModelOption]
    }

    private func selectSuggestedModelOnFirstRun() {
        guard !didSuggestModel else { return }
        didSuggestModel = true
        guard !hasCompletedSetup, selectedModelOption == .defaultOption,
              let suggestion = suggestedModels.first
        else { return }
        selectedModelID = suggestion.rawValue
    }

    private var shouldShowCleanupPage: Bool {
        guard let selectedModelOption else { return false }
        return selectedModelOption.provider != .voxtralCore
    }

    public let cleanupModels: [CleanupModel] = [.petalW1, .appleIntelligence, .cloud, .off]

    public func isAvailable(_ cleanup: CleanupModel) -> Bool {
        cleanup != .appleIntelligence || foundationModelClient.isAvailable()
    }

    private var pendingCleanupDownload: Bool {
        cleanupModel.isLocal && !cleanupDownload.state.isDownloaded
    }

    public var shortcutTrigger: ShortcutTrigger? {
        ShortcutAction.dictate.acceptedTrigger(in: shortcut)
    }

    public var shortcutLabel: String {
        shortcutTrigger?.keyCaps.joined(separator: " ") ?? "your shortcut"
    }

    public var shortcut: ShortcutSetting {
        get { pushToTalkShortcut }
        set {
            $pushToTalkShortcut.withLock { $0 = newValue }
            onShortcutRecorded?()
        }
    }

    func welcomeAppeared() async {
        await soundClient.play(.welcome)
    }

    public func task() async {
        selectSuggestedModelOnFirstRun()
        await monitorPermissions()
    }

    private func monitorPermissions() async {
        guard !isPreviewMode else { return }
        while !Task.isCancelled {
            await refreshPermissionStatus()
            do {
                try await clock.sleep(for: .seconds(1))
            } catch {
                return
            }
        }
    }

    public func cleanupModelTapped(_ model: CleanupModel) {
        $cleanupModel.withLock { $0 = model }
    }

    public func selectedModelChanged() {
        modelDownloadViewModel.selectedModelChanged()
        lastError = nil
    }

    public func microphonePermissionButtonTapped() async {
        if isPreviewMode {
            microphonePermissionState = .authorized
            lastError = nil
            return
        }

        let granted = await permissionsClient.requestMicrophonePermission()
        await refreshPermissionStatus()

        if granted || microphoneAuthorized {
            lastError = nil
            return
        }

        if microphonePermissionState == .denied {
            await permissionsClient.openMicrophonePrivacySettings()
            lastError = "Turn on microphone access in System Settings, then return to Petal."
            return
        }

        lastError = "Petal needs microphone access to hear you."
    }

    public func minimizeToMiniWindow() {
        onMinimize?()
    }

    public func completeSetup() {
        $hasCompletedSetup.withLock { $0 = true }
        onCompleted?()
    }

    public func accessibilityPermissionButtonTapped() async {
        if isPreviewMode {
            accessibilityAuthorized = true
            lastError = nil
            return
        }

        await permissionsClient.promptForAccessibilityPermission()
        await refreshPermissionStatus()

        if accessibilityAuthorized {
            lastError = nil
            return
        }

        await permissionsClient.openGuidedAccessibilityPrivacySettings()
        lastError = "Turn on Petal in System Settings, then return to Petal."
    }

    private func refreshPermissionStatus() async {
        let granted = (microphoneAuthorized, accessibilityAuthorized)
        microphonePermissionState = await permissionsClient.microphonePermissionState()
        accessibilityAuthorized = await permissionsClient.hasAccessibilityPermission()
        if (microphoneAuthorized, accessibilityAuthorized) != granted { lastError = nil }
    }
}

extension OnboardingModel {
    public static func makePreview(
        page: Page = .welcome,
        configure: (OnboardingModel) -> Void = { _ in }
    ) -> OnboardingModel {
        let model = OnboardingModel(initialPage: page, isPreviewMode: true)
        configure(model)
        return model
    }
}
