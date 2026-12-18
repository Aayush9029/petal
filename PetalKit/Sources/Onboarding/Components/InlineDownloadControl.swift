import Shared
import SwiftUI

struct InlineDownloadControl: View {
    let state: ModelDownloadState
    var sizeLabel: String?
    var isCompact = false
    let onDownload: () -> Void
    var onPause: (() -> Void)?
    var onResume: (() -> Void)?
    let onCancel: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            switch state {
            case .notDownloaded:
                action(sizeLabel.map { "Download · \($0)" } ?? "Download", onDownload)

            case .failed:
                action("Try Again", onDownload)

            case .preparing:
                ProgressView()
                    .controlSize(.small)
                action("Cancel", onCancel)

            case let .downloading(progress):
                Text("\(Int((progress.fraction * 100).rounded()))%")
                    .font((isCompact ? Font.caption : .subheadline).weight(.semibold).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .contentTransition(.numericText(value: progress.fraction))
                    .animation(.smooth(duration: 0.3), value: progress.fraction)
                if let onPause {
                    action("Pause", onPause)
                } else {
                    action("Cancel", onCancel)
                }

            case .paused:
                if let onResume {
                    action("Resume", onResume)
                }
                action("Cancel", onCancel)

            case .downloaded:
                Label("Downloaded", systemImage: "checkmark")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
        }
        .frame(minHeight: isCompact ? 22 : 28)
    }

    private func action(_ title: String, _ handler: @escaping () -> Void) -> some View {
        Button(title, action: handler)
            .buttonStyle(OnboardingInlineButtonStyle(isCompact: isCompact))
    }
}

#Preview {
    VStack(alignment: .trailing, spacing: 12) {
        InlineDownloadControl(state: .notDownloaded, sizeLabel: "1.0 GB", onDownload: {}, onCancel: {})
        InlineDownloadControl(state: .preparing, onDownload: {}, onCancel: {})
        InlineDownloadControl(state: .downloading(.init(fraction: 0.42, statusText: "")), onDownload: {}, onPause: {}, onResume: {}, onCancel: {})
        InlineDownloadControl(state: .downloading(.init(fraction: 0.42, statusText: "")), onDownload: {}, onCancel: {})
        InlineDownloadControl(state: .paused(.init(fraction: 0.42, statusText: "")), onDownload: {}, onPause: {}, onResume: {}, onCancel: {})
        InlineDownloadControl(state: .downloaded, onDownload: {}, onCancel: {})
    }
    .padding()
}
