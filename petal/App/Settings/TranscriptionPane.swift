import AppFeature
import ModelDownloadFeature
import Shared
import SwiftUI

struct TranscriptionPane: View {
    @Bindable var viewModel: SettingsViewModel

    var body: some View {
        SettingsPaneLayout {
            SettingsSection(title: "Speech Model") {
                SettingsGlassContainer {
                    LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible())], spacing: 10) {
                        ForEach(viewModel.visibleModelOptions) { option in
                            modelCard(for: option)
                        }
                    }
                }
            }

        }
    }

    private func modelCard(for option: ModelOption) -> some View {
        ModelSelectorCard(
            option: option,
            isSelected: viewModel.selectedModelID == option.rawValue,
            isWarming: viewModel.selectedModelID == option.rawValue && viewModel.isWarmingModel,
            downloadState: viewModel.downloadState(for: option),
            canDownload: viewModel.canStartDownload,
            onDeleteDownloadedModel: { viewModel.deleteSpeechModelButtonTapped(option) },
            onPauseDownload: { viewModel.downloadModel.pauseButtonTapped() },
            onResumeDownload: { Task { await viewModel.downloadModel.resumeButtonTapped() } },
            onCancelDownload: { viewModel.downloadModel.cancelButtonTapped() }
        ) {
            Task { await viewModel.modelOptionTapped(option) }
        }
    }
}
