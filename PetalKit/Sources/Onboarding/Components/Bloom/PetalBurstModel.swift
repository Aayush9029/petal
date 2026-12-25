import Foundation
import Observation

@MainActor
@Observable
final class PetalBurstModel {
    private(set) var start: Date?
    @ObservationIgnored private var replays = false

    /// A burst always plays to its end. A second visit after the pop queues one more, so that no frame jumps.
    func pointerEntered() {
        guard start != nil else {
            start = .now
            return
        }
        replays = elapsed(at: .now) > PetalBloomPainter.pop
    }

    func pointerExited() {
        replays = false
    }

    func elapsed(at date: Date) -> Double {
        start.map { date.timeIntervalSince($0) } ?? 0
    }

    func play() async {
        guard start != nil else { return }
        do {
            try await Task.sleep(for: .seconds(PetalBloomPainter.burstDuration))
        } catch {
            return
        }
        start = replays ? .now : nil
        replays = false
    }
}
