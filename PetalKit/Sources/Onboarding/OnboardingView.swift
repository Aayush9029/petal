import SwiftUI
import UI

public struct OnboardingView: View {
    @Bindable var model: OnboardingModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(model: OnboardingModel) {
        self.model = model
    }

    public var body: some View {
        OnboardingPageContainer(
            showsBack: model.showBack,
            backAction: { model.moveBack() },
            primaryTitle: model.currentPrimaryTitle,
            primaryDisabled: model.primaryDisabled,
            primaryAction: { Task { await model.primaryActionTapped() } }
        ) {
            ZStack {
                page
                    .id(model.currentPage)
                    .transition(OnboardingPageTransition(reduceMotion: reduceMotion))
            }
            .animation(.smooth(duration: 0.35), value: model.currentPage)
        }
        .frame(width: 820, height: 512)
        .ignoresSafeArea()
        .onChange(of: model.selectedModelID) { _, _ in
            model.selectedModelChanged()
        }
        .task { await model.task() }
    }

    @ViewBuilder
    private var page: some View {
        switch model.currentPage {
        case .welcome: WelcomePage(model: model)
        case .shortcut: ShortcutPage(model: model)
        case .permissions: PermissionsPage(model: model)
        case .historyRetention: HistoryRetentionPage(model: model)
        case .model: ModelSelectionPage(model: model)
        case .cleanup: CleanupPage(model: model)
        case .ready: ReadyPage(model: model)
        }
    }
}

#Preview("Welcome") {
    OnboardingView(model: .makePreview(page: .welcome))
}

#Preview("Shortcut") {
    OnboardingView(model: .makePreview(page: .shortcut))
}

#Preview("Permissions") {
    OnboardingView(model: .makePreview(page: .permissions))
}

#Preview("History Retention") {
    OnboardingView(model: .makePreview(page: .historyRetention))
}

#Preview("Model Selection") {
    OnboardingView(model: .makePreview(page: .model))
}

#Preview("Cleanup") {
    OnboardingView(model: .makePreview(page: .cleanup))
}

#Preview("Ready") {
    OnboardingView(model: .makePreview(page: .ready))
}
