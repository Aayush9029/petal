import AppFeature
import Assets
import Shared
import SwiftUI
import UI

struct ModelSelectorCard: View {
    let option: ModelOption
    let isSelected: Bool
    var isWarming = false
    let downloadState: SettingsViewModel.DownloadState
    private var isEnabled: Bool { downloadState != .deleting }
    let onDeleteDownloadedModel: () -> Void
    let onPauseDownload: () -> Void
    let onResumeDownload: () -> Void
    let onCancelDownload: () -> Void
    let action: () -> Void
    @State private var isHovering = false

    @Environment(\.colorSchemeContrast) private var contrast

    private static let cornerRadius: CGFloat = 14

    var body: some View {
        Button {
            guard isEnabled else { return }
            action()
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .top) {
                    iconView
                    Spacer(minLength: 8)
                    trailingAccessory
                        .frame(minHeight: 22)
                        .hidden()
                }

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 5) {
                        Text(option.displayName)
                            .font(.body.weight(.semibold))
                            .lineLimit(1)

                        if option.isRecommended {
                            Image(systemName: "star.fill")
                                .font(.caption2)
                                .foregroundStyle(isSelected ? AnyShapeStyle(.primary) : AnyShapeStyle(.yellow))
                                .help("Recommended")
                                .accessibilityLabel("Recommended")
                        }

                        if option.supportsStreamingTranscription {
                            Image(systemName: "text.bubble.fill")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                                .help("Live transcript")
                                .accessibilityLabel("Live transcript")
                        }
                    }

                    Text(statusText ?? compactSummary)
                        .font(.caption)
                        .foregroundStyle(statusStyle)
                        .lineLimit(2, reservesSpace: true)
                }

                HStack(spacing: 10) {
                    ModelScoreMeter(kind: .speed, score: option.descriptor.speedScore)
                    ModelScoreMeter(kind: .quality, score: option.descriptor.smartScore)
                    Spacer(minLength: 4)
                    sizeChip
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .contentShape(.rect(cornerRadius: Self.cornerRadius))
        }
        .buttonStyle(.plain)
        .overlay(alignment: .topTrailing) {
            trailingAccessory
                .frame(minHeight: 22)
                .padding(12)
        }
        .settingsSelection(isSelected, in: cardShape)
        .overlay {
            cardShape
                .strokeBorder(borderColor, lineWidth: isSelected || isWarming ? 2 : 1)
                .allowsHitTesting(false)
        }
        .settingsGlass(in: cardShape)
        .opacity(isEnabled ? 1 : 0.55)
        .contextMenu { contextMenuItems }
        .onHover { isHovering = $0 }
        .accessibilityElement(children: .combine)
        .accessibilityValue(accessibilityState)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .animation(.easeInOut(duration: 0.18), value: isSelected)
        .animation(.easeInOut(duration: 0.18), value: isWarming)
        .animation(.easeInOut(duration: 0.18), value: downloadState)
        .animation(.easeOut(duration: 0.12), value: isHovering)
    }

    private var cardShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)
    }

    private var borderColor: Color {
        if isWarming { return .orange }
        if isSelected { return .primary }
        if contrast == .increased { return .primary.opacity(0.6) }
        return .primary.opacity(isHovering ? 0.2 : 0.07)
    }

    @ViewBuilder
    private var sizeChip: some View {
        if let size = option.sizeLabel {
            HStack(spacing: 3) {
                Text(size)
                    .monospacedDigit()
                    .foregroundStyle(isSelected ? AnyShapeStyle(.primary.opacity(0.78)) : AnyShapeStyle(.secondary))
                if isOnDisk {
                    Image(systemName: "checkmark")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.primary)
                }
            }
            .font(.caption2.weight(.medium))
            .help(isOnDisk ? "Downloaded" : "Download size")
        }
    }

    private var statusText: String? {
        switch downloadState {
        case .queued: "Waiting for the current download"
        case .preparing: "Preparing the download…"
        case let .downloading(progress): [percent(progress), progress.speedText].compactMap(\.self).joined(separator: " · ")
        case let .paused(progress): "Paused at \(percent(progress))"
        case .failed: "The download failed. Click to try again."
        case .deleting: "Deleting…"
        case .ready, .needsDownload: isWarming ? "Warming up" : nil
        }
    }

    private func percent(_ progress: ModelDownloadState.Progress) -> String {
        progress.fraction.formatted(.percent.precision(.fractionLength(0)))
    }

    private var statusStyle: AnyShapeStyle {
        if case .failed = downloadState { return AnyShapeStyle(.red) }
        if isWarming { return AnyShapeStyle(.orange) }
        return isSelected ? AnyShapeStyle(.primary.opacity(0.78)) : AnyShapeStyle(.secondary)
    }

    private var isOnDisk: Bool {
        option.requiresDownload && downloadState == .ready
    }

    private var accessibilityState: String {
        switch downloadState {
        case .ready:
            if isWarming { return "Warming up" }
            if isSelected { return "Selected" }
            return option.requiresDownload ? "Downloaded" : "Ready"
        case .needsDownload: return "Not downloaded"
        case .deleting: return "Deleting"
        case .queued: return "Waiting to download"
        case .preparing: return "Preparing"
        case let .downloading(progress): return "Downloading, \(Int((progress.fraction * 100).rounded())) percent"
        case .paused: return "Paused"
        case let .failed(message): return message
        }
    }

    private var compactSummary: String {
        switch option {
        case .appleSpeech: "Built-in, private transcription."
        case .telegramTinyASR: "English, Russian, and Ukrainian on device."
        case .telegramTinyASRLatin: "English, Spanish, Italian, and Portuguese on device."
        case .cohereTranscribe2Nano: "Ultra-fast 14-language dictation on Metal 4."
        case .cohereTranscribe: "Top-ranked accuracy in 14 languages on ANE."
        case .qwen3ASR17B8bit: "Most accurate multilingual transcription."
        case .orukFourier2B8bit: "High-accuracy English (noncommercial, CC BY-NC 4.0)."
        case .parakeetUnified06B: "Live English transcription as you speak."
        case .nemotronUnified06B: "Live transcription in 25 European languages."
        case .parakeetTDT06BV3: "Fast dictation in 25 European languages."
        case .parakeetTDTCTC110M: "Lightweight, instant English dictation."
        case .whisperLargeV3Turbo: "High-quality transcription in 99 languages."
        case .mini3b8bit: "A smaller smart model with lower memory use."
        }
    }

    private var icon: Image {
        option.provider.icon
    }

    private var iconView: some View {
        icon
            .resizable()
            .aspectRatio(contentMode: .fit)
            .frame(width: 34, height: 34)
            .clipShape(.rect(cornerRadius: 9))
            .shadow(color: .black.opacity(0.12), radius: 2, y: 1)
            .accessibilityHidden(true)
    }

    @ViewBuilder
    private var trailingAccessory: some View {
        switch downloadState {
        case .ready:
            if isWarming {
                ProgressView()
                    .controlSize(.small)
                    .tint(.orange)
            }
        case .needsDownload:
            ModelGetBadge()
                .allowsHitTesting(false)
        case .queued:
            ModelDownloadButton(title: "Remove from Queue", symbol: "xmark", action: action)
        case .deleting, .preparing:
            ProgressView()
                .controlSize(.small)
        case let .downloading(progress):
            HStack(spacing: 6) {
                ModelDownloadButton(title: "Pause Download", symbol: "pause.fill", action: onPauseDownload)
                    .overlay { CircularDownloadProgress(fraction: progress.fraction, size: 20, lineWidth: 2) }
                ModelDownloadButton(title: "Cancel Download", symbol: "xmark", action: onCancelDownload)
            }
        case .paused:
            HStack(spacing: 6) {
                ModelDownloadButton(title: "Resume Download", symbol: "play.fill", action: onResumeDownload)
                ModelDownloadButton(title: "Cancel Download", symbol: "xmark", action: onCancelDownload)
            }
        case .failed:
            Image(systemName: "exclamationmark.circle.fill")
                .font(.title3)
                .foregroundStyle(.red)
        }
    }

    @ViewBuilder
    private var contextMenuItems: some View {
        switch downloadState {
        case .ready where option.requiresDownload:
            Button("Delete Download…", systemImage: "trash", role: .destructive, action: onDeleteDownloadedModel)
        case .downloading:
            Button("Pause Download", systemImage: "pause.circle", action: onPauseDownload)
            Button("Cancel Download", systemImage: "xmark.circle", role: .destructive, action: onCancelDownload)
        case .paused:
            Button("Resume Download", systemImage: "play.circle", action: onResumeDownload)
            Button("Cancel Download", systemImage: "xmark.circle", role: .destructive, action: onCancelDownload)
        default:
            EmptyView()
        }
    }
}
