import Observation

@MainActor
@Observable
final class LiveWaveformModel {
    private(set) var samples: [Double]

    private var targetLevel: Double = 0
    private var displayedLevel: Double = 0

    init(sampleCount: Int) {
        samples = Array(repeating: 0, count: sampleCount)
    }

    /// Keeps at least `count` samples. The added ones are silence at the old end, and the buffer
    /// never shrinks, so a row that widens again shows real history.
    func reserve(_ count: Int) {
        guard count > samples.count else { return }
        samples.insert(contentsOf: repeatElement(0, count: count - samples.count), at: 0)
    }

    func updateLevel(_ level: Double) {
        targetLevel = min(max(level, 0), 1)
    }

    func run(sampleInterval: Duration) async {
        let clock = ContinuousClock()

        while !Task.isCancelled {
            advance()
            try? await clock.sleep(for: sampleInterval)
        }
    }

    private func advance() {
        let coefficient = targetLevel > displayedLevel ? 0.68 : 0.46
        displayedLevel += (targetLevel - displayedLevel) * coefficient

        samples.removeFirst()
        samples.append(displayedLevel)
    }
}
