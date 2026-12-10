import AppFeature
import Shared
import SwiftUI

struct DictionaryPane: View {
    @Bindable var model: DictionaryModel
    @FocusState private var focus: DictionaryField?

    var body: some View {
        let entries = model.visibleEntries
        ZStack(alignment: .bottom) {
            Group {
                if model.entries.isEmpty {
                    DictionaryEmptyState(onAdd: model.addButtonTapped)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if entries.isEmpty {
                    ContentUnavailableView.search(text: model.searchText)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        list(entries)
                            .padding(.top, 6)
                    }
                    .scrollIndicators(.hidden)
                    .safeAreaPadding(.bottom, 96)
                }
            }
            .frame(width: SettingsLayout.contentWidth, alignment: .topLeading)
            .frame(maxHeight: .infinity, alignment: .top)
            .padding(.horizontal, SettingsLayout.contentPadding)

            if !model.entries.isEmpty {
                bottomBar
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background { SettingsBackdrop() }
        .onChange(of: model.focusedEntryID) { _, id in
            focus = id.map(DictionaryField.heard)
        }
        .onDisappear(perform: model.onDisappear)
        .animation(.snappy(duration: 0.2), value: model.entries.count)
    }

    private func list(_ entries: [DictionaryEntry]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            DictionaryColumnHeader()
            SettingsPanel {
                ForEach(entries) { entry in
                    if entry.id != entries.first?.id {
                        SettingsCardDivider()
                            .padding(.leading, 14)
                    }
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

    private var bottomBar: some View {
        HStack(spacing: 10) {
            SettingsSearchField(prompt: "Search words", text: $model.searchText)
            Button(action: model.addButtonTapped) {
                Image(systemName: "plus")
                    .font(.body.weight(.semibold))
                    .frame(width: 40, height: 40)
                    .contentShape(.circle)
            }
            .buttonStyle(.plain)
            .settingsGlass(in: .circle, interactive: true)
            .keyboardShortcut("n", modifiers: .command)
            .help("Add Word")
            .accessibilityLabel("Add Word")
        }
        .frame(maxWidth: 410)
        .padding(.horizontal, 26)
        .padding(.bottom, 12)
    }
}

enum DictionaryField: Hashable {
    case heard(DictionaryEntry.ID)
    case word(DictionaryEntry.ID)
}
