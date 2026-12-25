import AppFeature
import Shared
import SwiftUI
import SwiftUINavigation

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
                        EmptyStateView.search(model.searchText)
                            .padding(.top, 40)
                    }
                }
                .padding(.top, 6)
            }
            .scrollIndicators(.never)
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
        .background { deleteShortcut }
        .bind($model.focus, to: $focus)
        .defaultFocus($focus, .draftHeard)
        .onDisappear(perform: model.onDisappear)
        .animation(.snappy(duration: 0.2), value: model.entries.count)
    }

    /// One fixed ⌘⌫ command. A shortcut on each row moved to the next row after a delete
    /// and fired again for the same key press.
    private var deleteShortcut: some View {
        Button("Delete Word", action: model.deleteShortcutPressed)
            .keyboardShortcut(.backspace, modifiers: .command)
            .disabled(model.focusedEntryID == nil)
            .opacity(0)
            .allowsHitTesting(false)
            .focusable(false)
            .accessibilityHidden(true)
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
                        heard: $model[heard: entry.id],
                        word: $model[word: entry.id],
                        onDelete: { model.deleteButtonTapped(entry.id) }
                    )
                    .transition(.opacity)
                }
            }
        }
    }
}
