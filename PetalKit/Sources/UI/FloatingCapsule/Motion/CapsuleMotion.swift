import Observation

// Multiple observation handlers can update the same timeline in a single frame.
@MainActor
@Observable
final class CapsuleMotion {
    var timeline = CapsuleTimeline()
    var isSettled = true
    var level = CapsuleTrackingSpring(0, omega: 4)

    func update(at now: Double, _ change: (inout CapsuleTimeline, Double) -> Void) {
        let before = timeline
        change(&timeline, now)
        guard timeline != before else { return }
        // An event can change what the timeline stores and start no motion.
        isSettled = timeline.isSettled(at: now)
    }
}
