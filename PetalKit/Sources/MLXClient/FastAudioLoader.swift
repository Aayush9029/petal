import Accelerate
import AVFoundation
import FluidAudio
import Foundation
import Shared

package enum FastAudioLoader {
    package struct WAVHeader: Sendable {
        package let audioFormat: UInt16
        package let channels: Int
        package let sampleRate: Int
        package let byteRate: Int
        package let bitsPerSample: Int
        package let dataOffset: Int
        package let dataSize: Int

        package var isPCMInt16: Bool { audioFormat == 1 && bitsPerSample == 16 }
        package var isIEEEFloat32: Bool { audioFormat == 3 && bitsPerSample == 32 }
        package var isStandardPCM: Bool {
            (audioFormat == 1 && (bitsPerSample == 16 || bitsPerSample == 24 || bitsPerSample == 32))
                || (audioFormat == 3 && bitsPerSample == 32)
        }

        package var durationSeconds: Double {
            guard byteRate > 0 else { return 0 }
            return Double(dataSize) / Double(byteRate)
        }
    }

    /// Reads only the leading header bytes to parse RIFF/WAVE metadata without initializing CoreAudio.
    package static func wavHeader(at url: URL) -> WAVHeader? {
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey]),
              let fileSize = values.fileSize,
              fileSize >= 44,
              let handle = try? FileHandle(forReadingFrom: url)
        else { return nil }
        defer { try? handle.close() }
        guard let prefix = try? handle.read(upToCount: min(fileSize, 4_096)) else { return nil }
        if let header = parseWAVHeader(in: prefix, fileSize: fileSize) {
            return header
        }
        guard fileSize > prefix.count else { return nil }
        try? handle.seek(toOffset: 0)
        guard let extended = try? handle.read(upToCount: min(fileSize, 65_536)) else { return nil }
        return parseWAVHeader(in: extended, fileSize: fileSize)
    }

    package static func wavDurationSeconds(at url: URL) -> Double? {
        wavHeader(at: url)?.durationSeconds
    }

    package static func isStandardPCMWAV(at url: URL) -> Bool {
        wavHeader(at: url)?.isStandardPCM == true
    }

    /// Decodes an audio file directly into 16 kHz mono Float32 samples.
    /// Uses a zero-copy mmap + Accelerate SIMD fast path for 16 kHz mono PCM WAV files,
    /// falling back to `FluidAudio.AudioConverter` for other sample rates, channel layouts, or containers.
    package static func loadMono16kFloatSamples(from url: URL) throws -> [Float] {
        if let mapped = try? Data(contentsOf: url, options: .mappedIfSafe),
           let header = parseWAVHeader(in: mapped, fileSize: mapped.count),
           header.channels == 1,
           header.sampleRate == speechSampleRate
        {
            if let fast = decodeMappedMonoWAV(mapped, header: header) {
                return fast
            }
        }
        return try AudioConverter().resampleAudioFile(url)
    }

    private static func decodeMappedMonoWAV(_ data: Data, header: WAVHeader) -> [Float]? {
        if header.isPCMInt16 {
            let sampleCount = header.dataSize / 2
            guard sampleCount > 0, header.dataSize % 2 == 0 else { return nil }
            return data.withUnsafeBytes { rawBuffer -> [Float]? in
                guard let base = rawBuffer.baseAddress else { return nil }
                let source = base.advanced(by: header.dataOffset)
                guard Int(bitPattern: source) % MemoryLayout<Int16>.alignment == 0 else { return nil }
                let int16Ptr = source.assumingMemoryBound(to: Int16.self)
                return [Float](unsafeUninitializedCapacity: sampleCount) { destination, initializedCount in
                    let dst = destination.baseAddress!
                    vDSP_vflt16(int16Ptr, 1, dst, 1, vDSP_Length(sampleCount))
                    var scale: Float = 1.0 / 32_768.0
                    vDSP_vsmul(dst, 1, &scale, dst, 1, vDSP_Length(sampleCount))
                    initializedCount = sampleCount
                }
            }
        }

        if header.isIEEEFloat32 {
            let sampleCount = header.dataSize / 4
            guard sampleCount > 0, header.dataSize % 4 == 0 else { return nil }
            return data.withUnsafeBytes { rawBuffer -> [Float]? in
                guard let base = rawBuffer.baseAddress else { return nil }
                let source = base.advanced(by: header.dataOffset)
                guard Int(bitPattern: source) % MemoryLayout<Float>.alignment == 0 else { return nil }
                let floatPtr = source.assumingMemoryBound(to: Float.self)
                return [Float](unsafeUninitializedCapacity: sampleCount) { destination, initializedCount in
                    destination.baseAddress!.update(from: floatPtr, count: sampleCount)
                    initializedCount = sampleCount
                }
            }
        }

        return nil
    }

    package static func parseWAVHeader(in data: Data, fileSize: Int) -> WAVHeader? {
        guard data.count >= 44 else { return nil }
        return data.withUnsafeBytes { raw -> WAVHeader? in
            guard let bytes = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return nil }
            let count = raw.count
            // "RIFF" ... "WAVE"
            guard bytes[0] == 0x52, bytes[1] == 0x49, bytes[2] == 0x46, bytes[3] == 0x46,
                  bytes[8] == 0x57, bytes[9] == 0x41, bytes[10] == 0x56, bytes[11] == 0x45
            else { return nil }

            var audioFormat: UInt16 = 0
            var channels = 0
            var sampleRate = 0
            var byteRate = 0
            var bitsPerSample = 0
            var hasFmt = false

            var offset = 12
            while offset + 8 <= count {
                let b0 = bytes[offset], b1 = bytes[offset + 1], b2 = bytes[offset + 2], b3 = bytes[offset + 3]
                let chunkSize = Int(readUInt32LE(bytes, at: offset + 4))
                let payloadOffset = offset + 8

                // "fmt "
                if b0 == 0x66, b1 == 0x6D, b2 == 0x74, b3 == 0x20 {
                    guard chunkSize >= 16, payloadOffset + 16 <= count else { return nil }
                    audioFormat = readUInt16LE(bytes, at: payloadOffset)
                    channels = Int(readUInt16LE(bytes, at: payloadOffset + 2))
                    sampleRate = Int(readUInt32LE(bytes, at: payloadOffset + 4))
                    byteRate = Int(readUInt32LE(bytes, at: payloadOffset + 8))
                    bitsPerSample = Int(readUInt16LE(bytes, at: payloadOffset + 14))
                    hasFmt = true
                } else if b0 == 0x64, b1 == 0x61, b2 == 0x74, b3 == 0x61 {
                    // "data"
                    guard hasFmt, channels > 0, sampleRate > 0, byteRate > 0, chunkSize > 0 else { return nil }
                    guard payloadOffset + chunkSize <= fileSize else { return nil }
                    return WAVHeader(
                        audioFormat: audioFormat,
                        channels: channels,
                        sampleRate: sampleRate,
                        byteRate: byteRate,
                        bitsPerSample: bitsPerSample,
                        dataOffset: payloadOffset,
                        dataSize: chunkSize
                    )
                }

                let padded = chunkSize + (chunkSize & 1)
                let (next, overflow) = payloadOffset.addingReportingOverflow(padded)
                guard !overflow, next > offset else { return nil }
                offset = next
            }
            return nil
        }
    }

    private static func readUInt16LE(_ bytes: UnsafePointer<UInt8>, at offset: Int) -> UInt16 {
        UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8)
    }

    private static func readUInt32LE(_ bytes: UnsafePointer<UInt8>, at offset: Int) -> UInt32 {
        UInt32(bytes[offset])
            | (UInt32(bytes[offset + 1]) << 8)
            | (UInt32(bytes[offset + 2]) << 16)
            | (UInt32(bytes[offset + 3]) << 24)
    }
}
