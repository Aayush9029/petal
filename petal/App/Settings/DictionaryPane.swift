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
        .background { deleteShortcut }
        .onChange(of: focus) { _, field in model.focus = field }
        .onAppear { perform(model.onAppear) }
        .onDisappear(perform: model.onDisappear)
        .animation(.snappy(duration: 0.2), value: model.entries.count)
    }

    /// The model moves focus only from an action. A second `onChange` from the model back to
    /// `focus` made AppKit and SwiftUI pass focus back and forth after a delete, and the app hung.
    private func perform(_ action: () -> Void) {
        action()
        if focus != model.focus { focus = model.focus }
    }

    /// One fixed ⌘⌫ command. A shortcut on each row moved to the next row after a delete
    /// and fired again for the same key press.
    private var deleteShortcut: some View {
        Button("Delete Word") { perform(model.deleteShortcutPressed) }
            .keyboardShortcut(.delete, modifiers: .command)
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
                    onAdd: { perform(model.addButtonTapped) }
                )
                ForEach(entries) { entry in
                    SettingsCardDivider()
                        .padding(.leading, 14)
                    DictionaryEntryRow(
                        entry: entry,
                        focus: $focus,
                        heard: $model[heard: entry.id],
                        word: $model[word: entry.id],
                        onDelete: { perform { model.deleteButtonTapped(entry.id) } }
                    )
                    .transition(.opacity)
                }
            }
        }
    }
}
