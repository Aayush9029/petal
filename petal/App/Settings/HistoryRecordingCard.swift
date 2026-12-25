import HistoryClient
import Shared
import SwiftUI
import UI

struct HistoryRecordingCard: View {
    let entry: TranscriptHistoryEntry
    let contents: HistoryEntryContents
    private var preferredText: String { contents.preferredText }
    private var audioURL: URL? { contents.audioURL }
    private var isFailed: Bool { entry.variants.count == 1 && entry.variants[id: "failed"] != nil }
    let isReprocessing: Bool
    let canCleanUp: Bool
    let playback: HistoryPlaybackModel
    let onCopy: (String) -> Void
    let onTranscribeAgain: () -> Void
    let onTranscribeAndCleanUp: () -> Void
    let onDelete: () -> Void
    /// Whether the card is picked in select mode, or nil outside of it.
    let isSelected: Bool?
    let onSelect: () -> Void
    @State private var isShowingCopyConfirmation = false

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 8) {
                modelIcon

                Text(entry.timestamp, format: .dateTime.hour().minute())
                    .font(.subheadline.weight(.semibold))
                    .monospacedDigit()

                if audioURL == nil {
                    Text(durationText)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                if let app = entry.app {
                    appLabel(app)
                }

                Spacer()

                if let isSelected {
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .font(.title2)
                        .foregroundStyle(isSelected ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary))
                        .contentTransition(.symbolEffect(.replace))
                        .frame(width: 28, height: 28)
                } else {
                    copyButton
                    reprocessMenu
                }
            }
            .buttonStyle(.borderless)

            if let cleanup = contents.cleanup {
                VStack(spacing: 0) {
                    HistoryTextBlock(title: "Cleaned Up", text: cleanup, isCleanup: true) { onCopy(cleanup) }
                    SettingsCardDivider()
                    HistoryTextBlock(title: "Transcript", text: contents.transcript) { onCopy(contents.transcript) }
                }
                .background(.quaternary.opacity(0.4), in: .rect(cornerRadius: 10, style: .continuous))
            } else {
                HistoryTranscriptText(text: displayTranscript)
                    .foregroundStyle(contents.transcript.isEmpty ? .secondary : .primary)
            }

            if let audioURL {
                HStack(spacing: 10) {
                    Button {
                        playback.playButtonTapped(entryID: entry.id, audioURL: audioURL)
                    } label: {
                        Image(systemName: playback.isPlaying(entry.id) ? "pause.fill" : "play.fill")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.white)
                            .contentTransition(.symbolEffect(.replace))
                            .frame(width: 28, height: 28)
                            .background(Color.accentColor.gradient, in: .circle)
                            .contentShape(.circle)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(playback.isPlaying(entry.id) ? "Pause" : "Play")

                    HistoryWaveformView(
                        samples: playback.waveforms[entry.id, default: []],
                        progress: playback.progress(for: entry.id),
                        onScrub: { playback.scrub(entryID: entry.id, audioURL: audioURL, to: $0) },
                        onPlay: { playback.playButtonTapped(entryID: entry.id, audioURL: audioURL) }
                    )

                    Text(durationText)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                .padding(.leading, 2)
            }
        }
        .padding(14)
        .background(Color(nsColor: .controlBackgroundColor), in: .rect(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(
                    isHighlighted
                        ? Color.accentColor.opacity(0.8)
                        : Color(nsColor: .separatorColor).opacity(0.7),
                    lineWidth: isHighlighted ? 2 : 1
                )
        }
        .contentShape(.rect(cornerRadius: 16))
        .overlay {
            if let isSelected {
                Button(action: onSelect) {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(Color.accentColor.opacity(isSelected ? 0.1 : 0))
                        .contentShape(.rect(cornerRadius: 16))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(preferredText.isEmpty ? displayTranscript : preferredText)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
        .contextMenu {
            Button(isSelected == true ? "Deselect" : "Select", systemImage: "checkmark.circle", action: onSelect)
            Divider()
            if let cleanup = contents.cleanup {
                Button("Copy Cleaned-Up Text", systemImage: "sparkles") { onCopy(cleanup) }
            }
            Button("Copy Transcript", systemImage: "doc.on.doc") { onCopy(contents.transcript) }
                .disabled(contents.transcript.isEmpty)
            Divider()
            Button("Delete from History", systemImage: "trash", role: .destructive, action: onDelete)
        }
        .task {
            if let audioURL {
                await playback.loadWaveform(for: entry.id, audioURL: audioURL)
            }
        }
        .task(id: isShowingCopyConfirmation) {
            guard isShowingCopyConfirmation else { return }
            try? await Task.sleep(for: .seconds(1.2))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.16)) {
                isShowingCopyConfirmation = false
            }
        }
    }

    private var isHighlighted: Bool {
        isSelected ?? (playback.activeEntryID == entry.id)
    }

    private var copyButton: some View {
        Button {
            onCopy(preferredText)
            withAnimation(.snappy(duration: 0.18)) {
                isShowingCopyConfirmation = true
            }
        } label: {
            Image(systemName: isShowingCopyConfirmation ? "checkmark" : "doc.on.doc")
                .contentTransition(.symbolEffect(.replace))
                .foregroundStyle(isShowingCopyConfirmation ? .green : .primary)
                .modifier(HistoryCardActionBackground())
        }
        .disabled(preferredText.isEmpty)
        .help(contents.cleanup == nil ? "Copy transcript" : "Copy cleaned-up text")
        .accessibilityLabel(contents.cleanup == nil ? "Copy transcript" : "Copy cleaned-up text")
    }

    @ViewBuilder
    private var reprocessMenu: some View {
        if isReprocessing {
            ProgressView()
                .controlSize(.small)
        } else {
            Menu {
                Button("Transcribe Again", systemImage: "arrow.clockwise", action: onTranscribeAgain)
                Button("Transcribe and Clean Up", systemImage: "sparkles", action: onTranscribeAndCleanUp)
                    .disabled(!canCleanUp)
            } label: {
                Image(systemName: "arrow.clockwise")
                    .modifier(HistoryCardActionBackground())
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
            .disabled(audioURL == nil)
            .help(canCleanUp ? "Transcribe this recording again" : "Transcribe this recording again. Turn on text cleanup in Intelligence to clean it up too.")
        }
    }

    private func appLabel(_ app: FocusedApp) -> some View {
        HStack(spacing: 4) {
            RouteIcon(trigger: .app(app.app), size: 16)
            Text(app.website ?? app.app.name)
                .lineLimit(1)
        }
        .font(.caption.weight(.medium))
        .foregroundStyle(.secondary)
        .padding(.leading, 3)
        .padding(.trailing, 8)
        .frame(height: 22)
        .background(Color.primary.opacity(0.06), in: .capsule)
        .help(app.website.map { "\(app.app.name) · \($0)" } ?? app.app.name)
    }

    private var modelIcon: some View {
        ModelOption.from(modelID: entry.modelID).provider.icon
            .resizable()
            .scaledToFill()
            .frame(width: 26, height: 26)
            .clipShape(.rect(cornerRadius: 7))
            .overlay(alignment: .bottomTrailing) {
                if isFailed {
                    Image(systemName: "exclamationmark.circle.fill")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.orange)
                        .background(.background, in: .circle)
                        .offset(x: 3, y: 3)
                }
            }
            .help(ModelOption.from(modelID: entry.modelID).displayName)
    }

    private var displayTranscript: String {
        if !contents.transcript.isEmpty {
            return contents.transcript
        }
        return isFailed ? "Transcription failed. Petal saved the recording, so you can try again." : "No speech was detected."
    }

    private var durationText: String {
        let total = max(0, Int(entry.audioDurationSeconds.rounded()))
        if total < 60 {
            return "\(total)s"
        }
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}
