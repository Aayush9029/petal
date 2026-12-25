import Shared
import SwiftUI

struct HistoryEmptyState: View {
    let isHistoryOff: Bool
    let onOpenAdvanced: () -> Void

    var body: some View {
        if isHistoryOff {
            historyOff
        } else {
            noRecordings
        }
    }

    private var historyOff: some View {
        VStack(spacing: 18) {
            VStack(spacing: 6) {
                Image(systemName: "waveform.slash")
                    .font(.system(size: 30, weight: .medium))
                    .foregroundStyle(.tertiary)
                    .padding(.bottom, 8)
                    .accessibilityHidden(true)
                Text("History Is Off")
                    .font(.title3.weight(.semibold))
                Text("Petal does not keep your transcripts or audio.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .multilineTextAlignment(.center)
            .accessibilityElement(children: .combine)

            Button("Open Advanced", action: onOpenAdvanced)
                .settingsGlassButtonStyle()
                .buttonBorderShape(.capsule)
                .controlSize(.large)
        }
    }

    private var noRecordings: some View {
        VStack(spacing: 14) {
            ZStack {
                Circle()
                    .fill(SettingsTab.history.fill.opacity(0.12))
                    .frame(width: 112, height: 112)
                SettingsIconTile(symbol: "waveform", fill: SettingsTab.history.fill, size: 64)
                    .shadow(color: SettingsTab.history.fill.opacity(0.35), radius: 10, y: 4)
            }
            .padding(.bottom, 4)

            VStack(spacing: 4) {
                Text("No Recordings")
                    .font(.title3.weight(.semibold))
                Text("Your saved recordings will appear here.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .multilineTextAlignment(.center)
        }
        .accessibilityElement(children: .combine)
    }
}

#Preview {
    HStack {
        HistoryEmptyState(isHistoryOff: false) {}
        HistoryEmptyState(isHistoryOff: true) {}
    }
    .frame(width: 720, height: 400)
}
