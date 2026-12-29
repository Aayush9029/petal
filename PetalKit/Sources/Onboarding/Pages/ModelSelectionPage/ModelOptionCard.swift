import Shared
import SwiftUI
import UI

struct ModelOptionCard: View {
    let option: ModelOption
    let isSelected: Bool
    var downloadState: ModelDownloadState?
    let onSelect: () -> Void
    let onDownload: () -> Void
    let onPause: () -> Void
    let onResume: () -> Void
    let onCancel: () -> Void

    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovering = false

    var body: some View {
        HStack(spacing: 10) {
            Button(action: onSelect) {
                HStack(spacing: 12) {
                    option.provider.icon
                        .resizable()
                        .scaledToFill()
                        .frame(width: 36, height: 36)
                        .clipShape(.rect(cornerRadius: 9))

                    VStack(alignment: .leading, spacing: 3) {
                        Text(option.displayName)
                            .font(.headline)
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)

                        detail
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .contentShape(.rect)
            }
            .buttonStyle(PressScaleButtonStyle())

            trailing
        }
        .padding(12)
        .frame(minHeight: 64)
        .onboardingCard(cornerRadius: 18, isSelected: isSelected)
        .opacity(isEnabled ? 1 : 0.4)
        .scaleEffect(isHovering && isEnabled ? 1.01 : 1.0)
        .animation(.easeOut(duration: 0.2), value: isHovering)
        .onHover { isHovering = $0 }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    @ViewBuilder
    private var detail: some View {
        if let downloadState, let progress = downloadState.progress {
            HStack(spacing: 8) {
                DownloadProgressBar(fraction: progress.fraction, isPaused: downloadState.isPaused)
                control(downloadState, isCompact: true)
            }
            .frame(height: 22)
        } else {
            OnboardingBadge(text: languages)
                .frame(height: 22)
        }
    }

    @ViewBuilder
    private var trailing: some View {
        if let downloadState {
            if downloadState.progress == nil {
                control(downloadState, isCompact: false)
            }
        } else {
            Text(sizeLabel)
                .font(.subheadline.monospacedDigit())
                .foregroundStyle(.secondary)
        }
    }

    private func control(_ state: ModelDownloadState, isCompact: Bool) -> some View {
        InlineDownloadControl(
            state: state,
            isCompact: isCompact,
            onDownload: onDownload,
            onPause: onPause,
            onResume: onResume,
            onCancel: onCancel
        )
    }

    private var sizeLabel: String {
        option.sizeLabel?.replacing("~", with: "") ?? "Built In"
    }

    private var languages: String {
        if option.provider == .telegram {
            return option.spokenLanguages.map { $0.code.uppercased() }.joined(separator: " · ")
        }
        return switch option.languageCount {
        case nil: "macOS languages"
        case 1?: "EN"
        case let count?: "\(count) languages"
        }
    }
}

#Preview {
    VStack(spacing: 10) {
        ModelOptionCard(option: .cohereTranscribe, isSelected: true, downloadState: .notDownloaded, onSelect: {}, onDownload: {}, onPause: {}, onResume: {}, onCancel: {})
        ModelOptionCard(option: .cohereTranscribe, isSelected: true, downloadState: .downloading(.init(fraction: 0.42, statusText: "")), onSelect: {}, onDownload: {}, onPause: {}, onResume: {}, onCancel: {})
        ModelOptionCard(option: .whisperLargeV3Turbo, isSelected: false, onSelect: {}, onDownload: {}, onPause: {}, onResume: {}, onCancel: {})
    }
    .frame(width: 365)
    .padding()
}
