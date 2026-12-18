import ModelDownloadFeature
import Shared
import SwiftUI

struct ModelSelectionPage: View {
    @Bindable var model: OnboardingModel

    private let columns = [GridItem(.flexible(), spacing: 10), GridItem(.flexible())]

    var body: some View {
        VStack(spacing: 28) {
            OnboardingHeader(
                title: "Choose a Speech Model",
                description: downloadModel.lastError ?? "Start with one of these. You can get more in Settings."
            )
            .onboardingEntrance()

            LazyVGrid(columns: columns, spacing: 10) {
                ForEach(model.suggestedModels) { option in
                    ModelOptionCard(
                        option: option,
                        isSelected: option.rawValue == model.selectedModelID,
                        downloadState: downloadState(for: option),
                        onSelect: { model.selectedModelID = option.rawValue },
                        onDownload: { Task { await downloadModel.downloadButtonTapped() } },
                        onPause: { downloadModel.pauseButtonTapped() },
                        onResume: { Task { await downloadModel.resumeButtonTapped() } },
                        onCancel: { downloadModel.cancelButtonTapped() }
                    )
                    .disabled(isDownloading && option.rawValue != model.selectedModelID)
                }
            }
            .onboardingEntrance(beat: 1)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(alignment: .topTrailing) { minimizeButton }
        .animation(.smooth(duration: 0.25), value: downloadModel.state)
    }

    @ViewBuilder
    private var minimizeButton: some View {
        if isDownloading {
            Button {
                model.minimizeToMiniWindow()
            } label: {
                Image(systemName: "rectangle.inset.topright.filled")
                    .font(.title2)
                    .foregroundStyle(.secondary)
                    .frame(width: 40, height: 40)
                    .contentShape(.rect)
            }
            .buttonStyle(PressScaleButtonStyle())
            .help("Minimize to a Small Window")
            .accessibilityLabel("Minimize to a Small Window")
            .offset(x: 24, y: -8)
            .transition(.opacity)
        }
    }

    private var downloadModel: ModelDownloadModel {
        model.modelDownloadViewModel
    }

    private var isDownloading: Bool {
        downloadModel.state.isActive || downloadModel.state.isPaused
    }

    private func downloadState(for option: ModelOption) -> ModelDownloadState? {
        guard option.rawValue == model.selectedModelID, option.requiresDownload else { return nil }
        return downloadModel.state
    }
}

#Preview("Model Selection") {
    OnboardingView(model: .makePreview(page: .model))
}

#Preview("Model Selection - Downloading") {
    OnboardingView(model: .makePreview(page: .model) { model in
        model.modelDownloadViewModel.state = .downloading(.init(fraction: 0.42, statusText: "", speedText: "18.2 MB/s"))
    })
}
