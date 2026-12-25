import AppFeature
import Assets
import HistoryClient
import Shared
import SwiftUI

struct HistoryPane: View {
    @Bindable var viewModel: SettingsViewModel
    @State private var readyCleanupModels: Set<CleanupModel> = []

    var body: some View {
        let days = viewModel.history.historyDays(matching: viewModel.historySearchText)
        ZStack(alignment: .bottom) {
            VStack(alignment: .leading, spacing: 0) {
                if !viewModel.history.hasLoadedHistory {
                    Color.clear
                } else if days.isEmpty {
                    emptyState
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 12, pinnedViews: [.sectionHeaders]) {
                            ForEach(days) { day in
                                Section {
                                    ForEach(day.entries) { entry in
                                        HistoryRecordingCard(
                                            entry: entry,
                                            contents: viewModel.history.contents(for: entry),
                                            isReprocessing: viewModel.reprocessingHistoryEntryID == entry.id,
                                            canCleanUp: readyCleanupModels.contains(viewModel.historyCleanupModel(for: entry)),
                                            playback: viewModel.historyPlayback,
                                            onCopy: { viewModel.copyButtonTapped($0) },
                                            onTranscribeAgain: {
                                                Task { await viewModel.reprocessHistoryEntry(entry, cleansUp: false) }
                                            },
                                            onTranscribeAndCleanUp: {
                                                Task { await viewModel.reprocessHistoryEntry(entry, cleansUp: true) }
                                            },
                                            onDelete: {
                                                viewModel.deleteHistoryEntry(entry)
                                            }
                                        )
                                    }
                                } header: {
                                    HistoryDayHeader(title: dayTitle(day), count: day.entries.count)
                                }
                            }
                        }
                    }
                    .scrollIndicators(.never)
                    .safeAreaPadding(.bottom, 96)
                }
            }
            .frame(width: SettingsLayout.contentWidth, alignment: .topLeading)
            .frame(maxHeight: .infinity, alignment: .top)
            .padding(.horizontal, SettingsLayout.contentPadding)

            if !days.isEmpty || !viewModel.historySearchText.isEmpty {
                SettingsSearchField(prompt: "Search recordings", text: $viewModel.historySearchText)
                    .frame(maxWidth: 360)
                    .padding(.horizontal, 26)
                    .padding(.bottom, 12)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background { SettingsBackdrop() }
        .task {
            // The check reads the Keychain, so it runs once and not for each search keystroke.
            readyCleanupModels = viewModel.readyCleanupModels
            await viewModel.history.historyTask()
        }
    }

    @ViewBuilder
    private var emptyState: some View {
        if !viewModel.historySearchText.isEmpty {
            EmptyStateView.search(viewModel.historySearchText)
        } else if viewModel.history.historyRetentionMode.keepsHistory {
            EmptyStateView(art: .emptyRecordings, title: "No Recordings", message: "Your saved recordings will appear here.")
        } else {
            EmptyStateView(art: .emptyHistoryOff, title: "History Is Off", message: "Petal does not keep your transcripts or audio.") {
                Button("Open Advanced") { viewModel.selectedTab = .advanced }
                    .settingsGlassButtonStyle()
                    .buttonBorderShape(.capsule)
                    .controlSize(.large)
            }
        }
    }

    private func dayTitle(_ day: TranscriptHistoryDay) -> String {
        guard let date = day.entries.first?.timestamp else { return day.day }
        if Calendar.current.isDateInToday(date) {
            return "Today"
        }
        if Calendar.current.isDateInYesterday(date) {
            return "Yesterday"
        }
        return date.formatted(.dateTime.weekday(.wide).month(.wide).day())
    }
}
