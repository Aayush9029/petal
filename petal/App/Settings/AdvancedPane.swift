import AppFeature
import HistoryClient
import Shared
import SwiftUI

struct AdvancedPane: View {
    @Bindable var viewModel: SettingsViewModel

    var body: some View {
        SettingsPaneLayout {
            SettingsPanelSection(title: "Storage") {
                SettingsControlRow(
                    title: "Save History",
                    description: "Choose what Petal keeps after transcription.",
                    symbol: "archivebox",
                    tint: .brown
                ) {
                    SettingsMenuPicker(
                        label: "Save History",
                        values: HistoryRetentionMode.allCases,
                        selection: viewModel.history.historyRetentionMode,
                        title: \.displayName
                    ) { mode in
                        viewModel.history.historyRetentionModeChanged(mode)
                    }
                }
                SettingsCardDivider()
                SettingsToggleRow(
                    title: "Extra Compression",
                    description: "Use smaller audio files with slightly lower fidelity.",
                    symbol: "arrow.down.right.and.arrow.up.left",
                    tint: .teal,
                    isOn: viewModel.compressHistoryAudio
                ) { value in viewModel.$compressHistoryAudio.withLock { $0 = value } }
                SettingsCardDivider()
                SettingsControlRow(
                    title: "History Folder",
                    description: viewModel.history.historyDirectoryDisplayPath,
                    symbol: "folder",
                    tint: .blue
                ) {
                    SettingsActionButton(title: "Open") {
                        viewModel.history.openHistoryInFinder()
                    }
                }
            }

            SettingsPanelSection(title: "Maintenance") {
                SettingsControlRow(
                    title: "Remove Saved Audio",
                    description: "Keep transcripts but delete their recording files.",
                    symbol: "waveform.badge.minus",
                    tint: .orange
                ) {
                    SettingsActionButton(title: "Delete…", tint: .red, action: viewModel.deleteHistoryMediaButtonTapped)
                }

                SettingsCardDivider()

                SettingsControlRow(
                    title: "Reset History",
                    description: "Permanently delete transcripts and saved audio.",
                    symbol: "trash",
                    tint: .red
                ) {
                    SettingsActionButton(title: "Delete All…", tint: .red, action: viewModel.deleteAllHistoryButtonTapped)
                }
            }

            SettingsPanelSection(title: "Diagnostics") {
                SettingsToggleRow(
                    title: "Diagnostic Logs",
                    description: "Record local details that help troubleshoot Petal.",
                    symbol: "doc.text.magnifyingglass",
                    tint: .gray,
                    isOn: viewModel.logsEnabled
                ) { value in viewModel.$logsEnabled.withLock { $0 = value } }
                SettingsCardDivider()
                SettingsToggleRow(
                    title: "Share Anonymous Usage Data",
                    description: "Sends simple, anonymized data, such as the app version, to make the next update better.",
                    symbol: "chart.bar",
                    tint: .green,
                    isOn: viewModel.shareUsageData
                ) { value in viewModel.$shareUsageData.withLock { $0 = value } }
                SettingsCardDivider()
                SettingsControlRow(
                    title: "Export Logs",
                    description: "Save a copy to share while troubleshooting.",
                    symbol: "square.and.arrow.up",
                    tint: .indigo
                ) {
                    SettingsActionButton(title: "Export…") {
                        viewModel.exportLogs()
                    }
                    .disabled(viewModel.logFileURL == nil)
                }
            }
        }
    }
}

