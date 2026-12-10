import AppFeature
import Shared
import SwiftUI
import SwiftUINavigation

struct SettingsView: View {
    @State private var columnVisibility = NavigationSplitViewVisibility.all
    @Bindable var viewModel: SettingsViewModel

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            List(selection: $viewModel.selectedTab.listSelection) {
                Section("Petal") {
                    sidebarRow(.general)
                    sidebarRow(.recording)
                    sidebarRow(.transcription)
                    sidebarRow(.dictionary)
                    sidebarRow(.intelligence)
                    sidebarRow(.router)
                }

                Section("Library") {
                    sidebarRow(.history)
                }

                Section("Support") {
                    sidebarRow(.advanced)
                }
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(SettingsLayout.sidebarWidth)
            .toolbar(removing: .sidebarToggle)
        } detail: {
            pane
                .id(viewModel.selectedTab)
                .transition(.opacity)
                .navigationTitle(viewModel.selectedTab.title)
                .navigationSplitViewColumnWidth(SettingsLayout.detailWidth)
        }
        .navigationSplitViewStyle(.balanced)
        .animation(.easeOut(duration: 0.16), value: viewModel.selectedTab)
        .alert($viewModel.destination.alert) { await viewModel.alertButtonTapped($0) }
    }

    private func sidebarRow(_ tab: SettingsTab) -> some View {
        HStack(spacing: 11) {
            SettingsTabIcon(tab: tab, size: 25)
            Text(tab.title)
                .font(.body.weight(.medium))
        }
        .padding(.vertical, 5)
        .tag(tab)
    }

    @ViewBuilder
    private var pane: some View {
        switch viewModel.selectedTab {
        case .general:
            GeneralPane(viewModel: viewModel)
        case .transcription:
            TranscriptionPane(viewModel: viewModel)
        case .dictionary:
            DictionaryPane(model: viewModel.dictionary)
        case .intelligence:
            IntelligencePane(viewModel: viewModel)
        case .router:
            RouterPane(viewModel: viewModel)
        case .recording:
            RecordingPane(viewModel: viewModel)
        case .history:
            HistoryPane(viewModel: viewModel)
        case .advanced:
            AdvancedPane(viewModel: viewModel)
        }
    }
}

#Preview("Settings") {
    SettingsView(viewModel: SettingsViewModel(appModel: AppModel.makePreview()))
        .frame(width: SettingsLayout.windowWidth, height: 680)
}
