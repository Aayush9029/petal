import Accelerate
import AVFoundation
import Foundation
import MLXClient
import Shared

public enum AudioImportError: LocalizedError {
    case unreadable

    public var errorDescription: String? { "Could not read the audio file." }
}

enum TranscriptionAudio {
    private static let trimThreshold: Float = 0.003

    static func durationSeconds(of url: URL) -> Double {
        if let wavDuration = FastAudioLoader.wavDurationSeconds(at: url), wavDuration > 0 {
            return wavDuration
        }
        guard let file = try? AVAudioFile(forReading: url), file.fileFormat.sampleRate > 0 else { return 0 }
        return Double(file.length) / file.fileFormat.sampleRate
    }

    @concurrent
    static func importFile(from source: URL, to destination: URL) async throws {
        if FastAudioLoader.isStandardPCMWAV(at: source) {
            let fm = FileManager.default
            if fm.fileExists(atPath: destination.path) {
                try? fm.removeItem(at: destination)
            }
            do {
                try fm.copyItem(at: source, to: destination)
                return
            } catch {
                try? fm.removeItem(at: destination)
            }
        }

        let input: AVAudioFile
        do {
            input = try AVAudioFile(forReading: source)
        } catch {
            throw AudioImportError.unreadable
        }
        let format = input.processingFormat
        let buffer = try buffer(format, frames: max(16_384, Int(min(format.sampleRate, 65_536))))
        let output = try AVAudioFile(forWriting: destination, settings: format.settings)
        do {
            while input.framePosition < input.length {
                try Task.checkCancellation()
                try input.read(into: buffer)
                guard buffer.frameLength > 0 else { break }
                try output.write(from: buffer)
            }
        } catch {
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
    }

    /// Loads audio into 16 kHz mono Float32 samples and applies silence detection, optional trimming,
    /// and optional auto-speed entirely in memory without writing intermediate WAV files.
    @concurrent
    static func prepareSamples(
        _ url: URL, trim: Bool, autoSpeed: Bool, onStage: @Sendable (TranscriptionStage) async -> Void
    ) async throws -> [Float]? {
        if trim { await onStage(.trimming) }
        let samples: [Float]
        do {
            samples = try FastAudioLoader.loadMono16kFloatSamples(from: url)
        } catch {
            throw AudioImportError.unreadable
        }
        try Task.checkCancellation()
        guard !samples.isEmpty else { return nil }

        let peak = maxMagnitude(samples)
        guard peak > 0 else { return nil }

        let range: Range<Int>
        if trim, peak > trimThreshold {
            range = audibleRange(in: samples)
        } else {
            range = 0..<samples.count
        }

        let duration = Double(range.count) / Double(speechSampleRate)
        let rate = autoSpeed ? autoSpeedRate(for: duration) ?? 1 : 1

        if rate > 1 {
            await onStage(.speeding)
            try Task.checkCancellation()
            return speedUp(samples, range: range, rate: rate)
        }

        if range.lowerBound == 0 && range.upperBound == samples.count {
            return samples
        }
        return Array(samples[range])
    }

    @concurrent
    static func prepare(
        _ url: URL, trim: Bool, autoSpeed: Bool, onStage: @Sendable (TranscriptionStage) async -> Void
    ) async throws -> URL? {
        if trim { await onStage(.trimming) }
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        let format = file.processingFormat
        let block = try buffer(format, frames: 16_384)
        var hasSignal = false
        var start = file.length
        var end: AVAudioFramePosition = 0
        while file.framePosition < file.length {
            try Task.checkCancellation()
            let offset = file.framePosition
            try file.read(into: block)
            guard block.frameLength > 0 else { break }
            let frameCount = Int(block.frameLength)
            for channel in 0..<Int(format.channelCount) {
                let ptr = block.floatChannelData![channel]
                var channelPeak: Float = 0
                vDSP_maxmgv(ptr, 1, &channelPeak, vDSP_Length(frameCount))
                if channelPeak == 0 { continue }
                hasSignal = true
                if trim, channelPeak > trimThreshold {
                    let samples = UnsafeBufferPointer(start: ptr, count: frameCount)
                    if let first = samples.firstIndex(where: { abs($0) > trimThreshold }),
                       let last = samples.lastIndex(where: { abs($0) > trimThreshold }) {
                        start = min(start, offset + Int64(first))
                        end = max(end, offset + Int64(last + 1))
                    }
                }
            }
            if !trim && hasSignal { break }
        }
        guard hasSignal else { return nil }
        let range = end - start > 1 ? start..<end : 0..<file.length
        let duration = Double(range.count) / format.sampleRate
        let rate = autoSpeed ? autoSpeedRate(for: duration) ?? 1 : 1
        guard range.count < file.length || rate > 1 else { return url }

        if rate > 1 { await onStage(.speeding) }
        let outputURL = FileManager.default.temporaryDirectory.appending(path: "petal-prepared-\(UUID()).wav")
        do {
            let output = try AVAudioFile(forWriting: outputURL, settings: format.settings)
            try write(file, range: range, rate: rate, to: output)
            return outputURL
        } catch {
            try? FileManager.default.removeItem(at: outputURL)
            throw error
        }
    }

    private static func maxMagnitude(_ samples: [Float]) -> Float {
        var peak: Float = 0
        samples.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress, !buffer.isEmpty else { return }
            vDSP_maxmgv(base, 1, &peak, vDSP_Length(buffer.count))
        }
        return peak
    }

    private static func audibleRange(in samples: [Float]) -> Range<Int> {
        let count = samples.count
        var start = 0
        var end = count
        samples.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            while start < count && abs(base[start]) <= trimThreshold {
                start += 1
            }
            while end > start && abs(base[end - 1]) <= trimThreshold {
                end -= 1
            }
        }
        return end - start > 1 ? start..<end : 0..<count
    }

    private static func speedUp(_ samples: [Float], range: Range<Int>, rate: Double) -> [Float] {
        let frameCount = Int(Double(range.count) / rate)
        guard frameCount > 0 else { return [] }
        let last = range.count - 1
        return samples.withUnsafeBufferPointer { buffer in
            let base = buffer.baseAddress! + range.lowerBound
            return [Float](unsafeUninitializedCapacity: frameCount) { destination, initializedCount in
                let dst = destination.baseAddress!
                for index in 0..<frameCount {
                    let position = Double(index) * rate
                    let left = min(Int(position), last)
                    let fraction = Float(position - Double(left))
                    dst[index] = base[left] + fraction * (base[min(left + 1, last)] - base[left])
                }
                initializedCount = frameCount
            }
        }
    }

    private static func autoSpeedRate(for duration: Double) -> Double? {
        switch duration {
        case ..<45: nil
        case 45..<90: 1.1
        case 90..<180: 1.2
        default: 1.25
        }
    }

    private static func write(_ file: AVAudioFile, range: Range<AVAudioFramePosition>, rate: Double, to output: AVAudioFile) throws {
        let format = file.processingFormat
        let result = try buffer(format, frames: 8_192)
        let input = try buffer(format, frames: Int(ceil(Double(result.frameCapacity) * rate)) + 1)
        let frameCount = Int(Double(range.count) / rate)
        var written = 0
        while written < frameCount {
            try Task.checkCancellation()
            let count = min(frameCount - written, Int(result.frameCapacity))
            let first = Int(Double(written) * rate)
            file.framePosition = range.lowerBound + Int64(first)
            try file.read(into: input, frameCount: min(input.frameCapacity, AVAudioFrameCount(clamping: range.upperBound - file.framePosition)))
            guard input.frameLength > 0 else { throw AudioImportError.unreadable }
            let last = Int(input.frameLength) - 1
            for channel in 0..<Int(format.channelCount) {
                let samples = input.floatChannelData![channel]
                let destination = result.floatChannelData![channel]
                for index in 0..<count {
                    let position = Double(written + index) * rate - Double(first)
                    let left = min(Int(position), last)
                    let fraction = Float(position - Double(left))
                    destination[index] = samples[left] + fraction * (samples[min(left + 1, last)] - samples[left])
                }
            }
            result.frameLength = AVAudioFrameCount(count)
            try output.write(from: result)
            written += count
        }
    }

    private static func buffer(_ format: AVAudioFormat, frames: Int) throws -> AVAudioPCMBuffer {
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(max(1, frames))) else {
            throw AudioImportError.unreadable
        }
        return buffer
    }
}
