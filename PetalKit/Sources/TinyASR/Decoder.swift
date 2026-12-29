import Accelerate
import Foundation

final class TinyASRDecoder {
    private final class Buffer {
        let pointer: UnsafeMutablePointer<Float>
        let count: Int

        init(_ count: Int = 512) {
            self.count = count
            pointer = .allocate(capacity: count)
            pointer.initialize(repeating: 0, count: count)
        }

        deinit {
            pointer.deinitialize(count: count)
            pointer.deallocate()
        }

        func argmax(in range: Range<Int>) -> Int {
            var index: vDSP_Length = 0
            var value: Float = 0
            vDSP_maxvi(pointer + range.lowerBound, 1, &value, &index, vDSP_Length(range.count))
            return range.lowerBound + Int(index)
        }
    }

    private let weights: TinyASRDecoderWeights
    private let embeddings: TinyASREmbeddings
    private let startsWord: [Bool]
    private let vocabularies: [[Range<Int>]]
    private var languageIndex = 0
    private let languages: [[Float]]
    private let tokens: Buffer
    private let durations = Buffer(5)
    private let joint = Buffer()
    private let projection = Buffer()
    private let language = Buffer()
    private let context = Buffer(1_024)
    private let hidden = Buffer()
    private let cell = Buffer()
    private let gates = Buffer(2_048)
    private let intermediate = Buffer()

    // W_ih × embedding + bias is independent of the recurrent state. Bound the cache to 2 MiB.
    private static let slots = 256
    private lazy var inputProducts = Buffer(Self.slots * 2_048)
    private var cachedIDs = [Int](repeating: -1, count: slots)

    init(weights: TinyASRDecoderWeights, embeddings: TinyASREmbeddings, metadata: TinyASRMetadata) throws {
        guard weights.tokenBlocks.count == metadata.langs.count,
            metadata.tokens.count == 32 + 1_024 * metadata.langs.count
        else {
            throw TinyASRError.invalidModel("decoder vocabulary")
        }
        self.weights = weights
        startsWord = metadata.tokens.map { $0.hasPrefix("▁") }
        exponentials = Buffer(metadata.tokens.count)
        tokens = Buffer(metadata.tokens.count)
        self.embeddings = embeddings
        languages = metadata.langDec
        vocabularies = try metadata.langs.indices.map { index in
            let start = 32 + index * 1_024
            guard let ids = metadata.allowedIDs[String(index)], ids.first == 0,
                ids.allSatisfy({ (0..<1_056).contains($0) || (start..<(start + 1_024)).contains($0) })
            else { throw TinyASRError.invalidModel("language IDs") }
            return IndexSet(ids).rangeView.map { $0 }
        }
    }

    func decode(_ features: [Float], with encoder: any TinyASREncoding, language index: Int) throws -> [Int] {
        guard languages.indices.contains(index) else {
            throw TinyASRError.invalidModel("encoder output")
        }
        languageIndex = index
        let ranges = vocabularies[index]
        hidden.pointer.update(repeating: 0, count: 512)
        cell.pointer.update(repeating: 0, count: 512)
        language.pointer.update(from: languages[index], count: 512)
        // Training prepends blank to the labels. Its projection alone omits the recurrent state.
        embeddings.write(0, to: context.pointer + 512)
        try advance(0)

        // The English beam's blank penalty causes insertions in the other languages.
        if index != 0 {
            var ids: [Int] = []
            var skip = 0
            try encoder.encodeSpeech(features, language: index) { values, _ in
                try values.withUnsafeBufferPointer { try greedy($0, ranges: ranges, ids: &ids, skip: &skip) }
            }
            return ids
        }

        // The longest TDT duration is four rows, so five buckets cover the current row and every successor.
        var history = [Piece]()
        var queue = Array(repeating: [Hypothesis](), count: 5)
        queue[0] = [Hypothesis(score: 0, prefix: Prefix(index: -1, state: snapshot()))]
        var start = 0
        try encoder.encodeSpeech(features, language: index) { values, total in
            try values.withUnsafeBufferPointer {
                try search($0, ranges: ranges, offset: start, total: total, queue: &queue, history: &history)
            }
            start += values.count / 512
        }
        guard let best = queue[start % 5].max(by: { $0.score < $1.score }) else { throw TinyASRError.inferenceFailed }
        var index = best.prefix.index
        var ids = [Int]()
        while index >= 0 {
            let piece = history[index]
            ids.append(piece.token)
            index = piece.parent
        }
        return ids.reversed()
    }

    private func greedy(
        _ input: UnsafeBufferPointer<Float>, ranges: [Range<Int>], ids: inout [Int], skip: inout Int
    ) throws {
        guard let base = input.baseAddress else { return }
        var frame = skip
        var sameFrame = 0
        while frame < input.count / 512 {
            try Task.checkCancellation()
            let token = try join(base + frame * 512, with: projection.pointer, ranges: ranges, blankPenalty: 0)
            guard tokens.pointer[token].isFinite else { throw TinyASRError.invalidAudio }
            if token != 0 {
                ids.append(token)
                try advance(token)
            }
            let duration = weights.tdt == nil ? 1 : durations.argmax(in: (token == 0 ? 1 : 0)..<5)
            if duration == 0 && sameFrame < 4 {
                sameFrame += 1
            } else {
                frame += max(1, duration)
                sameFrame = 0
            }
        }
        skip = frame - input.count / 512
    }

    private struct Piece {
        let parent: Int
        let token: Int
    }

    // Durations can reach the same prefix at different times. Share one recurrent state between those paths.
    // Only active paths retain the tree. The transcript needs just the parent indices and tokens.
    private final class Prefix {
        let index: Int
        var state: Buffer
        var pending: Int
        private var children: [(Int, Prefix)] = []

        init(index: Int, state: Buffer, pending: Int = 0) {
            self.index = index
            self.state = state
            self.pending = pending
        }

        func adding(_ token: Int, to history: inout [Piece]) -> Prefix {
            guard token != 0 else { return self }
            if let existing = children.first(where: { $0.0 == token }) { return existing.1 }
            let next = Prefix(index: history.count, state: state, pending: token)
            history.append(Piece(parent: index, token: token))
            children.append((token, next))
            return next
        }
    }

    private struct Hypothesis {
        var score: Float
        let prefix: Prefix
        var sameFrame = 0
    }

    private struct Step {
        let token: Int
        let duration: Int
        let score: Float
    }

    private let exponentials: Buffer

    private func snapshot() -> Buffer {
        let result = Buffer(weights.tdt == nil ? 1_024 : 2_048)
        result.pointer.update(from: projection.pointer, count: 512)
        (result.pointer + 512).update(from: context.pointer + 512, count: 512)
        if weights.tdt != nil {
            (result.pointer + 1_024).update(from: hidden.pointer, count: 512)
            (result.pointer + 1_536).update(from: cell.pointer, count: 512)
        }
        return result
    }

    private func prepare(_ prefix: Prefix) throws {
        guard prefix.pending != 0 else { return }
        let state = prefix.state.pointer
        (context.pointer + 512).update(from: state + 512, count: 512)
        if weights.tdt != nil {
            hidden.pointer.update(from: state + 1_024, count: 512)
            cell.pointer.update(from: state + 1_536, count: 512)
        }
        try advance(prefix.pending)
        prefix.state = snapshot()
        prefix.pending = 0
    }

    private func logSum(_ buffer: Buffer, ranges: [Range<Int>], maximum: Float) -> Float {
        var sum: Float = 0
        var offset = -maximum
        for range in ranges {
            var count = Int32(range.count)
            let scratch = exponentials.pointer
            vDSP_vsadd(buffer.pointer + range.lowerBound, 1, &offset, scratch, 1, vDSP_Length(count))
            vvexpf(scratch, scratch, &count)
            var part: Float = 0
            vDSP_sve(scratch, 1, &part, vDSP_Length(count))
            sum += part
        }
        return maximum + logf(sum)
    }

    private func merge(_ path: Hypothesis, into bucket: inout [Hypothesis]) {
        if let index = bucket.firstIndex(where: { $0.prefix === path.prefix }) {
            let old = bucket[index].score
            bucket[index].score = max(old, path.score) + log1pf(expf(-abs(old - path.score)))
        } else {
            bucket.append(path)
        }
    }

    private func steps(
        _ frame: UnsafePointer<Float>, using state: Buffer, ranges: [Range<Int>], candidates: inout [Step]
    ) throws {
        let timed = weights.tdt != nil
        let margin: Float = timed ? 2.5 : 1.5
        let first = try join(frame, with: state.pointer, ranges: ranges, blankPenalty: timed ? 1 : 1.2)
        let top = tokens.pointer[first]
        guard top.isFinite else { throw TinyASRError.invalidAudio }
        let normalizer = logSum(tokens, ranges: ranges, maximum: top)
        var second = first
        // If the entire remaining probability mass is below the margin, no runner-up can qualify.
        if normalizer - top >= log1pf(expf(-margin)) {
            tokens.pointer[first] = -.infinity
            for range in ranges {
                let candidate = tokens.argmax(in: range)
                if tokens.pointer[candidate] > tokens.pointer[second] { second = candidate }
            }
            tokens.pointer[first] = top
        }

        candidates.removeAll(keepingCapacity: true)
        let durationNorm = timed ? logSum(durations, ranges: [0..<5], maximum: durations.pointer[durations.argmax(in: 0..<5)]) : 0
        for choice in 0..<(second == first ? 1 : 2) {
            let token = choice == 0 ? first : second
            let value = tokens.pointer[token]
            guard value >= top - margin else { break }
            if timed {
                // A blank must advance. A label may share a frame with the next label.
                let range = (token == 0 ? 1 : 0)..<5
                let cutoff = durations.pointer[durations.argmax(in: range)] - margin
                for duration in range where durations.pointer[duration] >= cutoff {
                    let score = value - normalizer + 0.5 * (durations.pointer[duration] - durationNorm)
                    candidates.append(Step(token: token, duration: duration, score: score))
                }
            } else {
                let score = value - normalizer + (startsWord[token] ? 0.1 : 0)
                candidates.append(Step(token: token, duration: 1, score: score))
            }
        }
        candidates.sort { $0.score > $1.score }
    }

    private func search(
        _ input: UnsafeBufferPointer<Float>, ranges: [Range<Int>], offset: Int, total: Int,
        queue: inout [[Hypothesis]], history: inout [Piece]
    ) throws {
        guard let base = input.baseAddress else { return }
        var candidates: [Step] = []
        let timed = weights.tdt != nil
        let threshold: Float = timed ? 1.25 : 2
        for row in 0..<(input.count / 512) {
            try Task.checkCancellation()
            let frame = offset + row
            var paths = queue[frame % 5]
            queue[frame % 5] = []
            while !paths.isEmpty {
                paths.sort { $0.score > $1.score }
                var stay: [Hypothesis] = []
                let minimum = paths[0].score - threshold
                for path in paths.prefix(2) where path.score >= minimum {
                    // Run the recurrent step only after a path survives pruning and duplicate merging.
                    try prepare(path.prefix)
                    try steps(base + row * 512, using: path.prefix.state, ranges: ranges, candidates: &candidates)
                    guard let best = candidates.first else { throw TinyASRError.inferenceFailed }
                    for step in candidates.prefix(2) where step.score >= best.score - 2.5 {
                        let prefix = path.prefix.adding(step.token, to: &history)
                        var next = Hypothesis(score: path.score + step.score, prefix: prefix)
                        if step.duration == 0 && path.sameFrame < 4 {
                            next.sameFrame = path.sameFrame + 1
                            merge(next, into: &stay)
                        } else {
                            let index = min(total, frame + max(1, step.duration))
                            merge(next, into: &queue[index % 5])
                        }
                    }
                }
                paths = stay
            }
        }
    }

    private func join(
        _ encoder: UnsafePointer<Float>, with prediction: UnsafePointer<Float>, ranges: [Range<Int>], blankPenalty: Float
    ) throws -> Int {
        var size: Int32 = 512
        vDSP_vadd(encoder, 1, prediction, 1, joint.pointer, 1, 512)
        vvtanhf(joint.pointer, joint.pointer, &size)
        if let tdt = weights.tdt {
            try tdt.durations.apply(joint.pointer, into: durations.pointer)
        }
        try weights.tokenBlocks[0].apply(joint.pointer, into: tokens.pointer)
        if languageIndex > 0 {
            let offset = 32 + languageIndex * 1_024
            try weights.tokenBlocks[languageIndex].apply(joint.pointer, into: tokens.pointer + offset)
        }
        tokens.pointer[0] -= blankPenalty
        var token = 0
        for range in ranges {
            let candidate = tokens.argmax(in: range)
            if tokens.pointer[candidate] > tokens.pointer[token] { token = candidate }
        }
        return token
    }

    private func advance(_ token: Int) throws {
        let x = context.pointer
        x.update(from: x + 512, count: 512)
        embeddings.write(token, to: x + 512)
        let y = intermediate.pointer
        if let tdt = weights.tdt {
            try recurrent(token, tdt, into: y)
        } else {
            y.update(repeating: 0, count: 512)
        }
        // The grouped convolution uses four adjacent channels of each of the last two embeddings.
        for i in 0..<512 {
            let first = (i / 4) * 4
            var sum: Float = 0
            for j in 0..<4 {
                let weight = i * 8 + j * 2
                sum += x[first + j] * weights.convolution[weight] + x[first + j + 512] * weights.convolution[weight + 1]
            }
            y[i] += max(0, sum) + language.pointer[i]
        }
        try weights.projection.apply(y, into: projection.pointer)
    }

    private func recurrent(_ token: Int, _ tdt: TinyASRDecoderWeights.TDT, into y: UnsafeMutablePointer<Float>) throws {
        let x = context.pointer
        let slot = token % Self.slots
        let product = inputProducts.pointer + slot * 2_048
        if cachedIDs[slot] != token {
            try tdt.input.apply(x + 512, into: product)
            cachedIDs[slot] = token
        }
        let g = gates.pointer
        try tdt.recurrent.apply(hidden.pointer, into: g)
        vDSP_vadd(g, 1, product, 1, g, 1, 2_048)
        applyGates()

        try tdt.hidden.apply(hidden.pointer, into: y)
    }

    private func applyGates() {
        // Evaluate the three sigmoids and tanh with one vector call, using sigmoid(x) = (1 + tanh(x/2))/2.
        let g = gates.pointer
        var half: Float = 0.5
        vDSP_vsmul(g, 1, &half, g, 1, 1_024)
        vDSP_vsmul(g + 1_536, 1, &half, g + 1_536, 1, 512)
        var size: Int32 = 2_048
        vvtanhf(g, g, &size)
        let c = cell.pointer
        let h = hidden.pointer
        for i in 0..<512 {
            c[i] = (g[i + 512] + 1) * 0.5 * c[i] + (g[i] + 1) * 0.5 * g[i + 1_024]
        }
        size = 512
        vvtanhf(h, c, &size)
        for i in 0..<512 { h[i] *= (g[i + 1_536] + 1) * 0.5 }
    }
}
