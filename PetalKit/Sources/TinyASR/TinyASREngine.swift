import Accelerate
import Foundation

public final class TinyASREngine {
    public let pack: TinyASRPack
    private let metadata: TinyASRMetadata
    private let features: TinyASRFeatures
    private let encoder: any TinyASREncoding
    private let decoder: TinyASRDecoder

    public init(folder: URL, pack: TinyASRPack = .recommended) async throws {
        try Task.checkCancellation()
        #if arch(arm64)
        self.pack = pack
        features = TinyASRFeatures()
        switch pack {
        case .enRuUk, .enEsItPt:
            guard #available(macOS 26, iOS 26, *) else { throw TinyASRError.metalUnavailable }
            async let pipelines = TinyMetalEncoder.compilePipelines()
            let model = try TZFFile(folder: folder, pack: pack)
            metadata = TinyASRMetadata.load(from: model)
            decoder = try TinyASRDecoder(
                weights: TinyASRDecoderWeights(model: model),
                embeddings: TinyASREmbeddings(model: model),
                metadata: metadata
            )
            try Task.checkCancellation()
            encoder = try await TinyMetalEncoder(model: model, pipelines: pipelines)
        case .coreML:
            metadata = try TinyASRMetadata.load(from: folder)
            decoder = try TinyASRDecoder(
                weights: TinyASRDecoderWeights(folder: folder),
                embeddings: TinyASREmbeddings(folder: folder),
                metadata: metadata
            )
            let vectors = metadata.langEmbed
            encoder = try autoreleasepool { try CoreMLEncoder(folder: folder, embeddings: vectors) }
        }
        try Task.checkCancellation()
        #else
        throw TinyASRError.metalUnavailable
        #endif
    }

    /// Accepts mono, 16 kHz, normalized PCM. Keep one instance per serial transcription session.
    public func transcribe(_ samples: [Float], language: String = "en") throws -> String {
        guard let index = metadata.langs.firstIndex(of: language) else {
            throw TinyASRError.unsupportedLanguage(language)
        }
        let padding = 12 * TinyASRFeatures.frameShift
        // Bound feature, projection and decoder storage for file imports.
        let limit = 90 * TinyASRFeatures.sampleRate
        var text: [String] = []
        var start = 0
        while start < samples.count {
            try Task.checkCancellation()
            let end = Self.nextBoundary(in: samples, from: start, limit: limit)
            let chunk = samples[start..<end]
            guard vDSP.sumOfSquares(chunk).isFinite else { throw TinyASRError.invalidAudio }
            if chunk.count >= 16 * 160, vDSP.maximumMagnitude(chunk) > 0.0001 {
                let part = try autoreleasepool {
                    // Keep both acoustic edges inside the valid convolutions, including the final word.
                    let mel = try features.extract(chunk, padding: padding)
                    let ids = try decoder.decode(mel, with: encoder, language: index)
                    return metadata.text(for: ids)
                }
                if !part.isEmpty { text.append(part) }
            }
            start = end
        }
        return text.joined(separator: " ")
    }

    static func nextBoundary(in samples: [Float], from start: Int, limit: Int) -> Int {
        guard samples.count - start > limit else { return samples.count }
        let window = 1_600
        let last = min(start + limit, samples.count - 4_800)
        let first = max(start + limit / 2, last - 5 * 16_000)
        var best = last
        var energy = Float.infinity
        for center in stride(from: last, through: first, by: -400) {
            let range = (center - window / 2)..<(center + window / 2)
            let level = vDSP.sumOfSquares(samples[range])
            if level < energy {
                best = center
                energy = level
            }
        }
        return best
    }
}
