import Accelerate
import CoreML
import Foundation

protocol TinyASREncoding {
    var maxFrames: Int { get }
    func encode(_ features: ArraySlice<Float>, language: Int, whileEncoding: () throws -> Void) throws -> [Float]
}

#if arch(arm64)
final class CoreMLEncoder: TinyASREncoding {
    // Reuse the short graph for every chunk. Loading the second graph also duplicates all three sets of weights.
    static let steps = 656
    let maxFrames = 2 * steps + 7

    private let models: [MLModel]
    private let embeddings: [[Float]]
    private let mel: MLMultiArray
    private let lang: MLMultiArray
    private let attention: MLMultiArray
    private let valid: MLMultiArray
    private let options: [MLPredictionOptions]
    private var previousCount = 0

    init(folder: URL, embeddings: [[Float]]) throws {
        self.embeddings = embeddings
        let steps = Self.steps
        let config = MLModelConfiguration()
        config.functionName = "full_t\(steps)"
        #if os(iOS)
        config.computeUnits = .cpuAndNeuralEngine
        #else
        config.computeUnits = .cpuAndGPU
        #endif

        models = try (1...3).map { part in
            try Task.checkCancellation()
            let url = folder.appending(path: TinyASRPack.prefix + "enc_p\(part).mlmodelc")
            do {
                return try MLModel(contentsOf: url, configuration: config)
            } catch {
                let fallback = MLModelConfiguration()
                fallback.functionName = config.functionName
                fallback.computeUnits = .cpuOnly
                return try MLModel(contentsOf: url, configuration: fallback)
            }
        }

        func tensor(_ shape: [Int]) throws -> MLMultiArray {
            try MLMultiArray(shape: shape.map(NSNumber.init(value:)), dataType: .float16)
        }
        mel = try tensor([1, 1, maxFrames, 80])
        lang = try tensor([1, 1, 192])
        attention = try tensor([1, 1, 1, steps])
        valid = try tensor([1, steps, 1])

        let first = MLPredictionOptions()
        first.outputBackings = ["h_out": try tensor([1, steps, 256])]
        let second = MLPredictionOptions()
        second.outputBackings = ["h_out": try tensor([1, steps, 512])]
        let third = MLPredictionOptions()
        third.outputBackings = [
            "enc_proj": try tensor([1, steps / 2, 512]),
            "enc_raw": try tensor([1, steps / 2, 512]),
        ]
        options = [first, second, third]
        _ = mel.withUnsafeMutableBytes { bytes, _ in bytes.initializeMemory(as: UInt8.self, repeating: 0) }
    }

    func encode(_ features: ArraySlice<Float>, language: Int, whileEncoding: () throws -> Void) throws -> [Float] {
        try whileEncoding()
        let count = features.count / 80
        guard features.count.isMultiple(of: 80), (9...maxFrames).contains(count), embeddings.indices.contains(language)
        else { throw TinyASRError.invalidAudio }
        let steps = (count - 7) / 2
        try mel.withUnsafeMutableBytes { bytes, _ in
            let result = features.withUnsafeBufferPointer { buffer in
                var source = vImage_Buffer(
                    data: UnsafeMutableRawPointer(mutating: buffer.baseAddress), height: 1,
                    width: vImagePixelCount(buffer.count), rowBytes: buffer.count * 4
                )
                var destination = vImage_Buffer(
                    data: bytes.baseAddress, height: 1, width: vImagePixelCount(buffer.count), rowBytes: buffer.count * 2
                )
                return vImageConvert_PlanarFtoPlanar16F(&source, &destination, 0)
            }
            guard result == kvImageNoError else { throw TinyASRError.invalidAudio }
            if count < previousCount {
                bytes[(count * 160)..<(previousCount * 160)].initializeMemory(as: UInt8.self, repeating: 0)
            }
        }
        previousCount = count
        lang.withUnsafeMutableBytes { bytes, _ in
            let values = bytes.bindMemory(to: Float16.self)
            for i in 0..<192 { values[i] = Float16(embeddings[language][i]) }
        }
        attention.withUnsafeMutableBytes { bytes, _ in
            let mask = bytes.bindMemory(to: Float16.self)
            for i in 0..<Self.steps { mask[i] = i < steps ? 0 : -10_000 }
        }
        valid.withUnsafeMutableBytes { bytes, _ in
            let mask = bytes.bindMemory(to: Float16.self)
            for i in 0..<Self.steps { mask[i] = i < steps ? 1 : 0 }
        }

        var inputs = ["feats": mel, "lang_vec": lang]
        for i in models.indices {
            try Task.checkCancellation()
            inputs["attn_mask"] = attention
            inputs["valid_mask"] = valid
            let provider = try MLDictionaryFeatureProvider(dictionary: inputs)
            let result = try models[i].prediction(from: provider, options: options[i])
            let name = i == 2 ? "enc_proj" : "h_out"
            guard let array = result.featureValue(for: name)?.multiArrayValue else {
                throw TinyASRError.invalidModel("encoder output")
            }
            if i == 2 {
                return try Self.projection(array, rows: (steps + 1) / 2)
            }
            inputs = ["h_in": array]
        }
        throw TinyASRError.inferenceFailed
    }

    static func projection(_ array: MLMultiArray, rows: Int) throws -> [Float] {
        guard array.dataType == .float16, array.shape.map(\.intValue) == [1, steps / 2, 512],
            array.strides[2].intValue == 1, rows > 0, rows <= steps / 2
        else {
            throw TinyASRError.invalidModel("encoder projection")
        }
        var output = [Float](repeating: 0, count: rows * 512)
        let result = array.withUnsafeBytes { input in
            output.withUnsafeMutableBytes { destination in
                var source = vImage_Buffer(
                    data: UnsafeMutableRawPointer(mutating: input.baseAddress),
                    height: vImagePixelCount(rows), width: 512, rowBytes: array.strides[1].intValue * 2
                )
                var target = vImage_Buffer(data: destination.baseAddress, height: vImagePixelCount(rows), width: 512, rowBytes: 512 * 4)
                return vImageConvert_Planar16FtoPlanarF(&source, &target, 0)
            }
        }
        guard result == kvImageNoError else { throw TinyASRError.inferenceFailed }
        return output
    }
}
#endif
