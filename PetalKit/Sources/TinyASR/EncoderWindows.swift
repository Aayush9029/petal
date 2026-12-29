import Accelerate
import Foundation

struct EncoderWindow: Equatable {
    let input: Range<Int>
    let output: Range<Int>

    private static let blend = 2
    static let bins = 80
    static let channels = 512

    static func plan(features: [Float], limit: Int) throws -> [Self] {
        guard features.count.isMultiple(of: bins) else { throw TinyASRError.invalidAudio }
        return try plan(count: features.count / bins, limit: limit) { target, range in
            quietCut(features, near: target, within: range)
        }
    }

    static func plan(count: Int, limit: Int, select: (Int, ClosedRange<Int>) -> Int) throws -> [Self] {
        guard count >= 9, limit >= 512 else {
            throw TinyASRError.invalidAudio
        }
        // Seven convolution frames, then two 2x reductions with the last odd step repeated.
        let total = (count - 5) / 4
        let capacity = (limit - 5) / 4
        if total <= capacity { return [Self(input: 0..<min(count, limit), output: 0..<total)] }

        let margin = 16 + blend
        let stride = capacity - 2 * margin
        let windowCount = (total - 2 * margin + stride - 1) / stride
        var windows: [Self] = []
        var first = 0
        for index in 1...windowCount {
            try Task.checkCancellation()
            let last: Int
            if index == windowCount {
                last = total
            } else {
                let minimum = max(first + margin, total - stride * (windowCount - index) - margin)
                let maximum = min(total - margin, first + stride + (index == 1 ? margin : 0))
                guard minimum <= maximum else { throw TinyASRError.invalidAudio }
                let target = max(minimum, min(maximum, total * index / windowCount))
                last = select(target, minimum...maximum)
            }

            // Matching the Zipformer downsampling phase requires a multiple of four 25 Hz output rows.
            let slack = capacity - (last - first)
            let start = max(0, min(first - slack / 2, total - capacity + 3)) & ~3
            let input = (start * 4)..<min(count, start * 4 + limit)
            let output = max(0, first - blend)..<min(total, last + blend)
            guard output.lowerBound >= start, output.upperBound <= start + (input.count - 5) / 4 else {
                throw TinyASRError.invalidAudio
            }
            windows.append(Self(input: input, output: output))
            first = last
        }
        return windows
    }

    private static func quietCut(_ features: [Float], near target: Int, within range: ClosedRange<Int>) -> Int {
        var best = target
        var cost = Float.infinity
        for row in max(range.lowerBound, target - 65)...min(range.upperBound, target + 65) {
            let sample = (row * 4 + 4) * bins
            let energy = vDSP.mean(features[(sample - 10 * bins)..<(sample + 10 * bins)])
            let score = energy + 0.01 * Float(abs(row - target))
            if score < cost {
                best = row
                cost = score
            }
        }
        return best
    }

    func append(_ frames: [Float], to result: inout [Float], after emitted: Int = 0) throws {
        let start = input.lowerBound / 4
        let written = emitted + result.count / Self.channels
        let overlap = written - output.lowerBound
        guard emitted <= output.lowerBound, (0...(2 * Self.blend)).contains(overlap), written <= output.upperBound,
            frames.count >= (output.upperBound - start) * Self.channels
        else {
            throw TinyASRError.invalidModel("overlapping encoder output")
        }
        for row in output.lowerBound..<written {
            let weight = Float(row - output.lowerBound + 1) / Float(overlap + 1)
            let dst = (row - emitted) * Self.channels
            let src = (row - start) * Self.channels
            for i in 0..<Self.channels {
                result[dst + i] += weight * (frames[src + i] - result[dst + i])
            }
        }
        let lower = (written - start) * Self.channels
        let upper = (output.upperBound - start) * Self.channels
        result.append(contentsOf: frames[lower..<upper])
    }
}

extension TinyASREncoding {
    func encodeSpeech(
        _ features: [Float], language: Int,
        consume: (ArraySlice<Float>, Int) throws -> Void
    ) throws {
        let windows = try EncoderWindow.plan(features: features, limit: maxFrames)
        guard let total = windows.last?.output.upperBound else { throw TinyASRError.invalidAudio }
        let channels = EncoderWindow.channels
        if windows.count == 1 {
            let end = windows[0].input.upperBound * EncoderWindow.bins
            let frames = try encode(features[..<end], language: language) {}
            guard frames.count == total * channels else { throw TinyASRError.inferenceFailed }
            return try consume(frames[...], total)
        }

        var result: [Float] = []
        result.reserveCapacity((maxFrames - 5) / 4 * channels)
        var emitted = 0
        for window in windows {
            try Task.checkCancellation()
            try autoreleasepool {
                let first = window.input.lowerBound * EncoderWindow.bins
                let end = window.input.upperBound * EncoderWindow.bins
                let frames = try encode(features[first..<end], language: language) {
                    // Keep the overlap mutable until both projections have contributed.
                    let ready = (window.output.lowerBound - emitted) * channels
                    if ready > 0 {
                        guard ready <= result.count else { throw TinyASRError.inferenceFailed }
                        try consume(result[..<ready], total)
                        result.removeFirst(ready)
                        emitted = window.output.lowerBound
                    }
                }
                try window.append(frames, to: &result, after: emitted)
            }
        }
        guard result.count == (total - emitted) * channels else { throw TinyASRError.inferenceFailed }
        try consume(result[...], total)
    }
}
