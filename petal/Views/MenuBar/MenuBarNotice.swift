import AppFeature
import SwiftUI
import UI

/// The recording bar's glass, drawn once and without motion.
struct MenuBarNotice: View {
    let notice: MenuBarContentViewModel.Notice

    var body: some View {
        FutureCapsuleSwatch {
            HStack(spacing: 10) {
                indicator
                Text(notice.text)
                    .font(.system(size: 12, weight: .semibold))
                    .monospacedDigit()
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, minHeight: 42)
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var indicator: some View {
        if let progress = notice.progress {
            CircularProgressRing(progress: progress, size: 16, lineWidth: 2.5)
        } else {
            Image(systemName: notice.isProblem ? "exclamationmark.triangle.fill" : "ellipsis")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(notice.isProblem ? .orange : .white)
                .frame(width: 16)
        }
    }
}

#Preview {
    VStack(spacing: 10) {
        MenuBarNotice(notice: .init(text: "Transcription failed", isProblem: true))
        MenuBarNotice(notice: .init(text: "Downloading Whisper Large V3 Turbo, 42% at 18.2 MB/s", progress: 0.42))
        MenuBarNotice(notice: .init(text: "Transcribing…"))
    }
    .padding()
    .frame(width: 312)
}
