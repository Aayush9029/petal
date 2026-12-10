import AppFeature
import Shared
import SwiftUI

struct DictionaryPane: View {
    @Bindable var model: DictionaryModel
    @FocusState private var focus: DictionaryModel.Field?

    var body: some View {
        let entries = model.visibleEntries
        ZStack(alignment: .bottom) {
            ScrollView {
                VStack(spacing: 24) {
                    list(entries)
                    if entries.isEmpty, !model.searchText.isEmpty {
                        ContentUnavailableView.search(text: model.searchText)
                    }
                }
                .padding(.top, 6)
            }
            .scrollIndicators(.hidden)
            .safeAreaPadding(.bottom, 96)
            .frame(width: SettingsLayout.contentWidth, alignment: .topLeading)
            .frame(maxHeight: .infinity, alignment: .top)
            .padding(.horizontal, SettingsLayout.contentPadding)

            if !model.entries.isEmpty {
                SettingsSearchField(prompt: "Search words", text: $model.searchText)
                    .frame(maxWidth: 360)
                    .padding(.bottom, 12)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background { SettingsBackdrop() }
        .onChange(of: model.focus) { _, field in focus = field }
        .onChange(of: focus) { _, field in model.focus = field }
        .onAppear(perform: model.onAppear)
        .onDisappear(perform: model.onDisappear)
        .animation(.snappy(duration: 0.2), value: model.entries.count)
    }

    private func list(_ entries: [DictionaryEntry]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            DictionaryColumnHeader()
            SettingsPanel {
                DictionaryDraftRow(
                    heard: $model.draftHeard,
                    word: $model.draftWord,
                    hint: model.draftHint,
                    focus: $focus,
                    onAdd: model.addButtonTapped
                )
                ForEach(entries) { entry in
                    SettingsCardDivider()
                        .padding(.leading, 14)
                    DictionaryEntryRow(
                        entry: entry,
                        focus: $focus,
                        onHeardChanged: { model.soundsLikeChanged(entry.id, to: $0) },
                        onWordChanged: { model.wordChanged(entry.id, to: $0) },
                        onDelete: { model.deleteButtonTapped(entry.id) }
                    )
                    .transition(.opacity)
                }
            }
        }
    }
}
