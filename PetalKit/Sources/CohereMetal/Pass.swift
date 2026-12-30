import Foundation
import Metal

final class Pass {
    enum Error: LocalizedError {
        case encoderUnavailable

        var errorDescription: String? {
            switch self {
            case .encoderUnavailable: "Could not create Metal compute command encoder"
            }
        }
    }

    let cb: MTLCommandBuffer
    private(set) var encoder: MTLComputeCommandEncoder
    private let profiler: Profiler?
    private var ended = false

    init(_ cb: MTLCommandBuffer, profiler: Profiler? = nil) throws {
        guard let encoder = cb.makeComputeCommandEncoder() else { throw Error.encoderUnavailable }
        self.cb = cb
        self.profiler = profiler
        self.encoder = encoder
    }

    func begin(_ category: String) throws -> MTLComputeCommandEncoder {
        guard !ended else { throw Error.encoderUnavailable }
        guard let profiler, let descriptor = profiler.passDescriptor(category) else { return encoder }
        encoder.endEncoding()
        ended = true
        guard let next = cb.makeComputeCommandEncoder(descriptor: descriptor) else { throw Error.encoderUnavailable }
        encoder = next
        ended = false
        return encoder
    }

    func end() {
        guard !ended else { return }
        ended = true
        encoder.endEncoding()
    }
}

/// GPU time per category, from stage-boundary timestamps (several sample buffers: each holds at most 4096 samples).
public final class Profiler {
    private static let perBuffer = 2048
    private var buffers: [MTLCounterSampleBuffer] = []
    private var labels: [String] = []
    private let device: MTLDevice
    private let set: MTLCounterSet

    public init?(device: MTLDevice) {
        guard device.supportsCounterSampling(.atStageBoundary),
              let set = device.counterSets?.first(where: { $0.name == MTLCommonCounterSet.timestamp.rawValue }) else { return nil }
        self.device = device
        self.set = set
    }

    func passDescriptor(_ category: String) -> MTLComputePassDescriptor? {
        let slot = labels.count % Profiler.perBuffer
        if slot == 0 {
            let d = MTLCounterSampleBufferDescriptor()
            d.counterSet = set
            d.sampleCount = Profiler.perBuffer * 2
            d.storageMode = .shared
            guard let b = try? device.makeCounterSampleBuffer(descriptor: d) else { return nil }
            buffers.append(b)
        }
        guard let sampleBuffer = buffers.last else { return nil }
        let d = MTLComputePassDescriptor()
        d.sampleBufferAttachments[0].sampleBuffer = sampleBuffer
        d.sampleBufferAttachments[0].startOfEncoderSampleIndex = slot * 2
        d.sampleBufferAttachments[0].endOfEncoderSampleIndex = slot * 2 + 1
        labels.append(category)
        return d
    }

    public func reset() { labels.removeAll(); buffers.removeAll() }

    /// Microseconds per category, largest first, after the command buffers have completed.
    public func report() -> [(String, Double, Int)] {
        var stamps: [UInt64] = []
        for (i, b) in buffers.enumerated() {
            let n = min(Profiler.perBuffer, labels.count - i * Profiler.perBuffer)
            guard let data = try? b.resolveCounterRange(0..<n * 2) else { return [] }
            stamps += data.withUnsafeBytes { Array($0.bindMemory(to: UInt64.self)) }
        }
        var totals: [String: (Double, Int)] = [:]
        for (i, label) in labels.enumerated() {
            guard 2 * i + 1 < stamps.count else { break }
            let a = stamps[2 * i], b = stamps[2 * i + 1]
            guard b >= a, a != 0 else { continue }
            let us = Double(b - a) / 1000  // Apple GPU timestamps are in nanoseconds
            totals[label, default: (0, 0)].0 += us
            totals[label, default: (0, 0)].1 += 1
        }
        return totals.map { ($0.key, $0.value.0, $0.value.1) }.sorted { $0.1 > $1.1 }
    }
}
