import Accelerate
import AVFoundation
import Foundation

public enum AudioImportError: LocalizedError {
    case unreadable

    public var errorDescription: String? { "Could not read the audio file." }
}

enum TranscriptionAudio {
    @concurrent
    static func importFile(from source: URL, to destination: URL) async throws {
        let input: AVAudioFile
        do {
            input = try AVAudioFile(forReading: source)
        } catch {
            throw AudioImportError.unreadable
        }
        let format = input.processingFormat
        let buffer = try buffer(format, frames: Int(min(format.sampleRate, 48_000)))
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

    @concurrent
    static func prepare(
        _ url: URL, trim: Bool, autoSpeed: Bool, onStage: @Sendable (TranscriptionStage) async -> Void
    ) async throws -> URL? {
        if !trim && !autoSpeed, let signal = fastWavHasSignal(url) {
            return signal ? url : nil
        }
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
            for channel in 0..<Int(format.channelCount) {
                let ptr = block.floatChannelData![channel]
                let frameCount = Int(block.frameLength)
                if !hasSignal {
                    var peak: Float = 0
                    vDSP_maxmgv(ptr, 1, &peak, vDSP_Length(frameCount))
                    hasSignal = peak > 0
                }
                if trim {
                    let samples = UnsafeBufferPointer(start: ptr, count: frameCount)
                    if let first = samples.firstIndex(where: { abs($0) > 0.003 }),
                       let last = samples.lastIndex(where: { abs($0) > 0.003 }) {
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

    /// Fast direct scan for non-zero samples in standard PCM/IEEE-Float RIFF WAV files.
    /// Returns `nil` to fall back to `AVAudioFile` for any non-standard or non-WAV file.
    private static func fastWavHasSignal(_ url: URL) -> Bool? {
        guard url.isFileURL, url.pathExtension.lowercased() == "wav" else { return nil }
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe), data.count >= 44 else { return nil }
        return data.withUnsafeBytes { raw -> Bool? in
            let total = raw.count
            guard raw.loadUnaligned(fromByteOffset: 0, as: UInt32.self) == 0x4646_4952,  // "RIFF"
                raw.loadUnaligned(fromByteOffset: 8, as: UInt32.self) == 0x4556_4157     // "WAVE"
            else { return nil }

            var audioFormat: UInt16 = 0
            var bitsPerSample: UInt16 = 0
            var hasFmt = false
            var dataStart = 0
            var dataBytes = 0
            var hasData = false
            var offset = 12
            while offset + 8 <= total {
                let chunkID = raw.loadUnaligned(fromByteOffset: offset, as: UInt32.self)
                let chunkSize = Int(raw.loadUnaligned(fromByteOffset: offset + 4, as: UInt32.self))
                let bodyStart = offset + 8
                guard chunkSize >= 0, bodyStart + chunkSize <= total else { return nil }
                if chunkID == 0x2074_6D66 {  // "fmt "
                    guard chunkSize >= 16 else { return nil }
                    audioFormat = raw.loadUnaligned(fromByteOffset: bodyStart, as: UInt16.self)
                    bitsPerSample = raw.loadUnaligned(fromByteOffset: bodyStart + 14, as: UInt16.self)
                    hasFmt = true
                } else if chunkID == 0x6174_6164 {  // "data"
                    dataStart = bodyStart
                    dataBytes = chunkSize
                    hasData = true
                    if hasFmt { break }
                }
                offset = bodyStart + chunkSize + (chunkSize & 1)
            }
            guard hasFmt, hasData else { return nil }
            if dataBytes == 0 { return false }
            guard let base = raw.baseAddress else { return nil }
            let payload = base.advanced(by: dataStart)

            if audioFormat == 1 && (bitsPerSample == 16 || bitsPerSample == 24 || bitsPerSample == 32) {
                // Any non-zero byte in signed PCM implies a non-zero sample.
                let words = dataBytes / 8
                for i in 0..<words {
                    if raw.loadUnaligned(fromByteOffset: dataStart + i * 8, as: UInt64.self) != 0 { return true }
                }
                for i in (words * 8)..<dataBytes {
                    if raw[dataStart + i] != 0 { return true }
                }
                return false
            } else if audioFormat == 3 && bitsPerSample == 32 && (dataBytes & 3) == 0 {
                let count = dataBytes / 4
                if (Int(bitPattern: payload) & 3) == 0 {
                    let fPtr = payload.assumingMemoryBound(to: Float.self)
                    var peak: Float = 0
                    vDSP_maxmgv(fPtr, 1, &peak, vDSP_Length(count))
                    return peak > 0
                }
                for i in 0..<count {
                    if raw.loadUnaligned(fromByteOffset: dataStart + i * 4, as: Float.self) != 0 { return true }
                }
                return false
            }
            return nil
        }
    }
}
