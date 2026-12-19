import Shared
import SwiftUI

struct HistoryRetentionPage: View {
    @Bindable var model: OnboardingModel

    var body: some View {
        VStack(spacing: 28) {
            OnboardingHeader(
                title: "Choose What to Keep",
                description: "Your history stays on your Mac."
            )
            .onboardingEntrance()

            HStack(spacing: 12) {
                OnboardingChoiceCard(
                    scene: .history(transcript: true, audio: true),
                    title: "Transcripts and Audio",
                    isSelected: model.historyRetentionMode == .both
                ) { model.$historyRetentionMode.withLock { $0 = .both } }

                OnboardingChoiceCard(
                    scene: .history(transcript: true, audio: false),
                    title: "Transcripts",
                    isSelected: model.historyRetentionMode == .transcripts
                ) { model.$historyRetentionMode.withLock { $0 = .transcripts } }

                OnboardingChoiceCard(
                    scene: .history(transcript: false, audio: false),
                    title: "Nothing",
                    isSelected: model.historyRetentionMode == .none
                ) { model.$historyRetentionMode.withLock { $0 = .none } }
            }
            .onboardingEntrance(beat: 1)
        }
    }
}

#Preview("History Retention") {
    OnboardingView(model: .makePreview(page: .historyRetention))
}

#Preview("History Retention - Nothing") {
    OnboardingView(model: .makePreview(page: .historyRetention) { model in
        model.$historyRetentionMode.withLock { $0 = .none }
    })
}
