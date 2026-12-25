import AppFeature
import Assets
import SwiftUI
import UI

struct MenuBarPopover: View {
    private static let transcriptListHeight: CGFloat = 236
    private static let cornerRadius: CGFloat = 14

    let viewModel: MenuBarContentViewModel
    var dismiss: () -> Void

    @State private var isAudioDropTargeted = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            permissionSection

            if let download = viewModel.download {
                MenuBarNotice(notice: .download(download))
            }
            if let notice = viewModel.notice {
                MenuBarNotice(notice: notice)
            }

            transcriptsSection

            Divider().padding(.horizontal, 4)
            recordingSection
            Divider().padding(.horizontal, 4)
            appSection
            Divider().padding(.horizontal, 4)
            PopupMenuRow(title: "Quit Petal", systemImage: "power", shortcut: KeyboardShortcut("q")) {
                viewModel.quit()
            }
        }
        .padding(8)
        .frame(width: PopupPanelController.contentWidth)
        .background {
            VisualEffectBackground()
                .clipShape(.rect(cornerRadius: Self.cornerRadius, style: .continuous))
        }
        .overlay {
            RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)
                .strokeBorder(.white.opacity(0.12), lineWidth: 0.5)
        }
        .clipShape(.rect(cornerRadius: Self.cornerRadius, style: .continuous))
        .overlay {
            if isAudioDropTargeted {
                audioDropOverlay
                    .transition(.opacity.combined(with: .scale(scale: 0.98)))
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            Task { await viewModel.audioFilesDropped(urls) }
            return !urls.isEmpty
        } isTargeted: {
            isAudioDropTargeted = $0
        }
        .animation(.easeOut(duration: 0.16), value: isAudioDropTargeted)
        .task(id: viewModel.visibleHistoryEntries) { await viewModel.loadHistoryMenu() }
    }

    @ViewBuilder
    private var permissionSection: some View {
        if viewModel.shouldShowPermissionsSection {
            VStack(spacing: 6) {
                if viewModel.needsMicrophonePermission {
                    PermissionCalloutRow(title: "Allow Microphone Access", systemImage: "mic.fill") {
                        viewModel.requestMicrophonePermission()
                        dismiss()
                    }
                }
                if viewModel.needsAccessibilityPermission {
                    PermissionCalloutRow(title: "Turn On Accessibility", systemImage: "hand.raised.fill") {
                        viewModel.requestAccessibilityPermission()
                        dismiss()
                    }
                }
            }
        }
    }

    private var transcriptsSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Recent Transcripts")
                    .foregroundStyle(.secondary)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 8)
                if viewModel.shouldShowHistoryMenu, !viewModel.historyMenuItems.isEmpty {
                    Button("Show All") {
                        viewModel.openHistory()
                        dismiss()
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.tint)
                }
            }
            .font(.caption.weight(.semibold))
            .padding(.horizontal, 8)
            .padding(.top, 6)

            transcriptList
                .frame(height: Self.transcriptListHeight)
        }
    }

    @ViewBuilder
    private var transcriptList: some View {
        if !viewModel.shouldShowHistoryMenu || viewModel.historyMenuItems.isEmpty {
            VStack(spacing: 10) {
                Image.emptyTranscripts
                    .accessibilityHidden(true)
                Text(emptyTranscriptsMessage)
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                VStack(spacing: 1) {
                    ForEach(viewModel.historyMenuItems) { entry in
                        TranscriptRow(
                            entry: entry,
                            copy: { viewModel.copyHistoryEntry(entry.id) },
                            delete: { viewModel.deleteHistoryEntry(entry.id) }
                        )
                    }
                }
            }
            .scrollIndicators(.never)
            .mask {
                LinearGradient(stops: [.init(color: .black, location: 0.88), .init(color: .clear, location: 1)], startPoint: .top, endPoint: .bottom)
            }
        }
    }

    private var emptyTranscriptsMessage: String {
        viewModel.shouldShowHistoryMenu ? "No transcripts yet" : "History is turned off"
    }

    private var recordingSection: some View {
        VStack(spacing: 2) {
            if viewModel.isRecording {
                PopupMenuRow(title: "Stop Recording", systemImage: "stop.fill", hint: viewModel.recordingShortcutHint, isDestructive: true) {
                    viewModel.stopRecording()
                    dismiss()
                }
            } else {
                PopupMenuRow(title: "Start Recording", systemImage: "mic.fill", hint: viewModel.recordingShortcutHint) {
                    viewModel.startRecording()
                    dismiss()
                }
            }

            PopupMenuRow(title: "Transcribe Audio File…", systemImage: "waveform", shortcut: KeyboardShortcut("o")) {
                viewModel.chooseAudioFile()
                dismiss()
            }
        }
    }

    private var appSection: some View {
        VStack(spacing: 2) {
            PopupMenuRow(title: "Petal Settings…", systemImage: "gearshape", shortcut: KeyboardShortcut(",")) {
                viewModel.openSettings()
                dismiss()
            }
            PopupMenuRow(title: "About Petal", systemImage: "info.circle") {
                viewModel.showAbout()
                dismiss()
            }
        }
    }

    private var audioDropOverlay: some View {
        VStack(spacing: 8) {
            Image(systemName: "plus.circle.fill")
                .font(.system(size: 30, weight: .semibold))
                .foregroundStyle(.tint)

            Text("Drop to Transcribe")
                .font(.headline)

            Text("Petal copies the transcript when it's done.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.regularMaterial)
        .clipShape(.rect(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(.tint, style: StrokeStyle(lineWidth: 2, dash: [6, 5]))
        }
        .padding(4)
        .allowsHitTesting(false)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Drop an audio file to transcribe it")
    }
}
