import AppFeature
import Shared
import SwiftUI
import UI

struct MenuBarNotice: View {
    let notice: MenuBarContentViewModel.Notice

    var body: some View {
        content
            .font(.system(size: 12, weight: .medium))
            .padding(.horizontal, 10)
            .padding(.vertical, 9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .settingsGlass(in: .rect(cornerRadius: 10, style: .continuous), tint: tint)
            .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var content: some View {
        switch notice {
        case let .problem(message):
            row(message, systemImage: "exclamationmark.triangle.fill", iconStyle: .orange)
        case let .activity(message):
            row(message, systemImage: "ellipsis", iconStyle: .secondary)
        case let .download(download):
            MenuBarDownload(download: download)
        }
    }

    private var tint: Color? {
        if case .problem = notice { return .orange.opacity(0.14) }
        return nil
    }

    private func row(_ message: String, systemImage: String, iconStyle: some ShapeStyle) -> some View {
        HStack(spacing: 8) {
            Image(systemName: systemImage)
                .foregroundStyle(iconStyle)
            Text(message)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct MenuBarDownload: View {
    let download: MenuBarContentViewModel.Download

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ViewThatFits(in: .horizontal) {
                headline(showsVerb: true)
                headline(showsVerb: false)
            }
            DottedProgressBar(fraction: download.fraction ?? 0)
                .opacity(download.isPaused ? 0.5 : 1)
        }
    }

    private func headline(showsVerb: Bool) -> some View {
        HStack(spacing: 4) {
            if showsVerb {
                Text(verb).foregroundStyle(.secondary)
            }
            download.model.provider.icon
                .resizable()
                .scaledToFit()
                .frame(width: 16, height: 16)
                .clipShape(.rect(cornerRadius: 5, style: .continuous))
                .accessibilityHidden(true)
            Text(download.model.shortName)
                .fontWeight(.semibold)
                .truncationMode(.tail)
            progress
                .layoutPriority(1)
        }
        .lineLimit(1)
    }

    @ViewBuilder
    private var progress: some View {
        if let fraction = download.fraction {
            Text("·").foregroundStyle(.secondary)
            Text(fraction, format: .percent.precision(.fractionLength(0)))
                .fontWeight(.bold)
                .monospacedDigit()
                .contentTransition(.numericText(value: fraction))
                .animation(.snappy(duration: 0.25), value: fraction)
            if let speed = download.speed {
                Text("at").foregroundStyle(.secondary)
                Text(speed)
                    .fontWeight(.bold)
                    .monospacedDigit()
                    .contentTransition(.numericText())
                    .animation(.snappy(duration: 0.25), value: speed)
            }
        }
    }

    private var verb: String {
        if download.isPaused { return "Paused" }
        return download.fraction == nil ? "Preparing" : "Downloading"
    }
}

#Preview {
    VStack(spacing: 10) {
        MenuBarNotice(notice: .problem("Transcription failed"))
        MenuBarNotice(notice: .activity("Transcribing…"))
        MenuBarNotice(notice: .download(.init(model: .whisperLargeV3Turbo, fraction: 0.42, speed: "18.2 MB/s")))
        MenuBarNotice(notice: .download(.init(model: .parakeetTDT06BV3, fraction: 0.8, speed: "104.6 MB/s")))
        MenuBarNotice(notice: .download(.init(model: .whisperLargeV3Turbo, fraction: 0.42, isPaused: true)))
        MenuBarNotice(notice: .download(.init(model: .whisperLargeV3Turbo)))
    }
    .padding()
    .frame(width: 312)
}
