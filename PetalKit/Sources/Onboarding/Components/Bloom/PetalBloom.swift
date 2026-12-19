import AppKit
import SwiftUI

/// The animated welcome scene. Give it a frame larger than the window: the grid fades out toward its edges.
struct PetalBloom: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @State private var start = Date.now

    var body: some View {
        TimelineView(.animation(paused: reduceMotion)) { timeline in
            Canvas { context, size in
                PetalBloomPainter(
                    time: reduceMotion ? PetalBloomPainter.settled : timeline.date.timeIntervalSince(start),
                    size: size,
                    ink: colorScheme == .dark ? .white : Color(red: 0.11, green: 0.11, blue: 0.12),
                    sways: !reduceMotion
                )
                .draw(in: &context)
            }
        }
        .accessibilityHidden(true)
        .task(id: reduceMotion) {
            start = .now
            guard !reduceMotion else { return }
            await playHaptics()
        }
    }

    private func playHaptics() async {
        let clock = ContinuousClock()
        let begin = clock.now
        let taps = PetalBloomPainter.popTimes.map { ($0, NSHapticFeedbackManager.FeedbackPattern.alignment) }
            + [(PetalBloomPainter.settle, .levelChange)]
        for (time, pattern) in taps {
            do {
                try await clock.sleep(until: begin + .seconds(time))
            } catch {
                return
            }
            NSHapticFeedbackManager.defaultPerformer.perform(pattern, performanceTime: .now)
        }
    }
}
