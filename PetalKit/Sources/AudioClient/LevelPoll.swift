import Foundation

/// Reads a level at a fixed interval until it is released. Confined to its queue.
final class LevelPoll: @unchecked Sendable {
    static let intervalMilliseconds = 60

    private let timer: any DispatchSourceTimer
    private let levelHandler: LevelHandler
    private let readLevel: () -> Double?
    private var processor = LevelProcessor()

    init(on queue: DispatchQueue, levelHandler: @escaping LevelHandler, readLevel: @escaping () -> Double?) {
        self.levelHandler = levelHandler
        self.readLevel = readLevel
        timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(Self.intervalMilliseconds))
        timer.setEventHandler { [weak self] in self?.poll() }
        timer.resume()
    }

    deinit {
        timer.cancel()
    }

    private func poll() {
        guard let level = readLevel() else { return }
        let smoothed = processor.process(level)
        DispatchQueue.main.async { [levelHandler] in levelHandler(smoothed) }
    }
}
