// Each in-flight command owns a distinct completion slot. Read it only after that command finishes.
struct DecodeQueue<Command> {
    static var maxInFlight: Int { 2 }
    static var stepGroupSize: Int { 8 }

    private var pending: [(command: Command, doneSlot: Int?, isEncoder: Bool)] = []
    private var nextSlot = 0
    private(set) var encoderGpuTime: Double = 0
    private let wait: (Command) -> (error: Error?, gpuTime: Double)
    private let readDone: (Int) -> Int32

    init(wait: @escaping (Command) -> (error: Error?, gpuTime: Double), readDone: @escaping (Int) -> Int32) {
        self.wait = wait
        self.readDone = readDone
    }

    private mutating func awaitOldest() -> (error: Error?, doneSlot: Int?) {
        let item = pending.removeFirst()
        let (error, gpuTime) = wait(item.command)
        if item.isEncoder, gpuTime > 0 { encoderGpuTime += gpuTime }
        return (error, item.doneSlot)
    }

    private mutating func waitIfFull() throws -> Bool {
        if pending.count == Self.maxInFlight {
            let (error, slot) = awaitOldest()
            if let error { throw error }
            if let slot, readDone(slot) != 0 { return true }
        }
        return false
    }

    mutating func submitEncoder(
        trackDone: Bool = false,
        _ build: (_ doneSlot: Int?) throws -> Command
    ) throws {
        _ = try waitIfFull()
        try Task.checkCancellation()
        let slot = trackDone ? nextSlot : nil
        let command = try build(slot)
        if trackDone { nextSlot = (nextSlot + 1) % Self.maxInFlight }
        pending.append((command, slot, true))
    }

    // Queue at most one extra group while the previous one is running.
    mutating func runDecode(
        maxSteps: Int,
        _ build: (_ stepOffset: Int, _ stepCount: Int, _ doneSlot: Int) throws -> Command
    ) throws -> Int {
        var encodedSteps = 0
        while encodedSteps < maxSteps {
            if try waitIfFull() { break }
            try Task.checkCancellation()
            let count = min(Self.stepGroupSize, maxSteps - encodedSteps)
            let slot = nextSlot
            let command = try build(encodedSteps, count, slot)
            nextSlot = (nextSlot + 1) % Self.maxInFlight
            pending.append((command, slot, false))
            encodedSteps += count
        }
        return encodedSteps
    }

    @discardableResult
    mutating func drain() -> Error? {
        var firstError: Error?
        while !pending.isEmpty {
            let (error, _) = awaitOldest()
            if firstError == nil, let error { firstError = error }
        }
        return firstError
    }
}
