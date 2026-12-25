import SwiftUI

struct FloatingCapsulePhaseContent: View {
    @Bindable var state: FloatingCapsuleState
    let phase: FloatingCapsuleState.Phase
    let blur: CGFloat
    var bars = WaveformMetrics.capsuleBars

    @ViewBuilder
    var body: some View {
        switch phase {
        case .hidden:
            Color.clear
        case .recording:
            recording
        case .confirmCancel:
            confirmCancel
        case .trimming, .speeding, .transcribing:
            processing
        case .refining:
            intelligenceProcessing
        case .copiedToClipboard:
            copiedToClipboard
        case .noSpeech:
            status(.silence, tint: .secondary, "No speech detected")
        case .accessibilityPrompt:
            accessibilityPrompt
        case .accessibilityEnabled:
            status(.checkmark, tint: .green, "Accessibility Enabled")
        case let .error(message):
            status(.warning, tint: .orange, message)
        }
    }

    private var recording: some View {
        RecordingCapsuleButton(
            level: state.level,
            blur: blur,
            transcribe: { state.onRecordingTapped?() },
            cancel: { state.onCancelRecordingTapped?() }
        )
    }

    private var confirmCancel: some View {
        CancelConfirmationCapsule(isActive: state.cancelCountdownActive)
    }

    private var processing: some View {
        ProcessingWaveform(bars: bars, rows: 7, tint: .primary, metrics: .floating)
            .floatingCapsuleChrome(blur: blur)
    }

    private var intelligenceProcessing: some View {
        IntelligenceProcessingWaveform(bars: bars, rows: 7, metrics: .floating)
            .shadow(color: .purple.opacity(0.35), radius: 5)
            .floatingCapsuleChrome(blur: blur)
    }

    private func status(_ glyph: DottedStatusGlyph.Kind, tint: Color, _ message: String) -> some View {
        HStack(spacing: 8) {
            DottedStatusGlyph(kind: glyph, tint: tint)

            Text(message)
                .font(.callout.weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .floatingCapsuleChrome(blur: blur)
        .accessibilityElement(children: .combine)
    }

    private var copiedToClipboard: some View {
        CopiedToClipboardCapsule(blur: blur)
    }

    private var accessibilityPrompt: some View {
        AccessibilityCapsuleButton(blur: blur) {
            state.onAccessibilityTapped?()
        }
    }
}
