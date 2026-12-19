import ModelDownloadFeature
import Shared
import SwiftUI

struct CleanupPage: View {
    @Bindable var model: OnboardingModel

    private let columns = [GridItem(.flexible(), spacing: 10), GridItem(.flexible())]

    var body: some View {
        VStack(spacing: 28) {
            OnboardingHeader(
                title: "Clean Up Transcripts",
                description: "Petal can remove filler words and fix punctuation."
            )
            .onboardingEntrance()

            LazyVGrid(columns: columns, spacing: 10) {
                ForEach(model.cleanupModels) { cleanup in
                    card(for: cleanup)
                        .disabled(!model.isAvailable(cleanup))
                }
            }
            .onboardingEntrance(beat: 1)
        }
        .animation(.smooth(duration: 0.25), value: model.cleanupModel)
        .task { model.cleanupDownload.task() }
    }

    @ViewBuilder
    private func card(for cleanup: CleanupModel) -> some View {
        if cleanup == .petalW1, model.cleanupModel == .petalW1 {
            OnboardingChoiceCard(
                scene: scene(for: cleanup),
                axis: .horizontal,
                title: cleanup.displayName,
                recommended: true,
                isSelected: true,
                onSelect: {}
            ) {
                InlineDownloadControl(
                    state: model.cleanupDownload.state,
                    sizeLabel: model.cleanupDownload.sizeLabel,
                    onDownload: { Task { await model.cleanupDownload.downloadButtonTapped() } },
                    onCancel: { model.cleanupDownload.cancelButtonTapped() }
                )
            }
        } else {
            OnboardingChoiceCard(
                scene: scene(for: cleanup),
                axis: .horizontal,
                title: cleanup.displayName,
                description: description(for: cleanup),
                recommended: cleanup == .petalW1,
                isSelected: model.cleanupModel == cleanup
            ) { model.cleanupModelTapped(cleanup) }
        }
    }

    private func description(for cleanup: CleanupModel) -> String? {
        guard model.isAvailable(cleanup) else { return "Not on this Mac." }
        return switch cleanup {
        case .off: "Pastes what you said."
        case .appleIntelligence: "Rewrites with your instructions."
        case .cloud: nil
        case .petalW1: "Condenses rambling."
        }
    }

    private func scene(for cleanup: CleanupModel) -> OnboardingScene {
        switch cleanup {
        case .off: .cleanupOff
        case .appleIntelligence: .cleanupAppleIntelligence
        case .cloud: .cleanupCloud
        case .petalW1: .cleanupPetalW1
        }
    }
}

#Preview("Cleanup - Off") {
    OnboardingView(model: .makePreview(page: .cleanup) { model in
        model.$cleanupModel.withLock { $0 = .off }
    })
}

#Preview("Cleanup - Petal W1") {
    OnboardingView(model: .makePreview(page: .cleanup) { model in
        model.$cleanupModel.withLock { $0 = .petalW1 }
    })
}

#Preview("Cleanup - Cloud") {
    OnboardingView(model: .makePreview(page: .cleanup) { model in
        model.$cleanupModel.withLock { $0 = .cloud }
    })
}
