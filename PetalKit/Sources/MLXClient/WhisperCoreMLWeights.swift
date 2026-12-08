import Darwin
import Foundation
import MLX

/// Reads compiled CoreML `.mlmodelc` weights (`model.mil` + `weights/weight.bin`) directly into MLX arrays.
///
/// Reconstructs palettized (4-bit and 6-bit LUT) projections plus rank-16 LoRA adapters on GPU,
/// fuses QKV / cross-KV projections, and optionally quantizes them for MLX's native `quantizedMM` kernels.
enum WhisperCoreMLWeightLoader {
    struct QuantizationConfig: Sendable {
        var encoderBits: Int?
        var decoderBits: Int?
        var lmHeadBits: Int?
        var groupSize: Int

        static let defaultConfig = QuantizationConfig(
            encoderBits: 8,
            decoderBits: 4,
            lmHeadBits: 4,
            groupSize: 64
        )
    }

    struct Linear: @unchecked Sendable {
        enum Storage {
            case dense(wT: MLXArray)
            case quantized(wq: MLXArray, scales: MLXArray, biases: MLXArray?, bits: Int, groupSize: Int)
        }

        let storage: Storage
        let bias: MLXArray?

        func callAsFunction(_ x: MLXArray) -> MLXArray {
            let y: MLXArray
            switch storage {
            case let .dense(wT):
                y = matmul(x, wT)
            case let .quantized(wq, scales, biases, bits, groupSize):
                y = quantizedMM(
                    x, wq, scales: scales, biases: biases,
                    transpose: true, groupSize: groupSize, bits: bits
                )
            }
            if let bias {
                return y + bias
            }
            return y
        }

        func evalArrays(into list: inout [MLXArray]) {
            switch storage {
            case let .dense(wT):
                list.append(wT)
            case let .quantized(wq, scales, biases, _, _):
                list.append(wq)
                list.append(scales)
                if let biases { list.append(biases) }
            }
            if let bias { list.append(bias) }
        }
    }

    struct LayerNormWeights: @unchecked Sendable {
        let weight: MLXArray
        let bias: MLXArray
    }

    struct MelWeights {
        let convReal: MLXArray    // [201, 400, 1] fp16
        let convImag: MLXArray    // [201, 400, 1] fp16
        let melFiltersT: MLXArray // [201, 128] fp16
    }

    struct EncoderLayerWeights: @unchecked Sendable {
        let selfAttnLN: LayerNormWeights
        let qkv: Linear
        let oProj: Linear
        let finalLN: LayerNormWeights
        let fc1: Linear
        let fc2: Linear
    }

    struct EncoderWeights: @unchecked Sendable {
        let conv1Weight: MLXArray // [1280, 3, 128] fp16
        let conv1Bias: MLXArray   // [1280] fp16
        let conv2Weight: MLXArray // [1280, 3, 1280] fp16
        let conv2Bias: MLXArray   // [1280] fp16
        let posEmbed: MLXArray    // [1500, 1280] fp16
        let layers: [EncoderLayerWeights]
        let lnPost: LayerNormWeights
    }

    struct DecoderLayerWeights: @unchecked Sendable {
        let selfAttnLN: LayerNormWeights
        let selfQKV: Linear
        let selfOProj: Linear
        let crossAttnLN: LayerNormWeights
        let crossQProj: Linear
        let crossKV: Linear
        let crossOProj: Linear
        let finalLN: LayerNormWeights
        let fc1: Linear
        let fc2: Linear
    }

    struct DecoderWeights: @unchecked Sendable {
        let embedTokens: MLXArray    // [51866, 1280] fp16
        let embedPositions: MLXArray // [448, 1280] fp16
        let lmHead: Linear
        let layers: [DecoderLayerWeights]
        let lnPost: LayerNormWeights
    }

    enum LoaderError: Error {
        case missingFile(String)
        case unsupportedMILLayout(String)
        case invalidBlobHeader(UInt64)
    }

    // MARK: - Public Loading Entry Points

    static func loadMel(from modelDirectory: URL) throws -> MelWeights {
        let bundle = modelDirectory.appending(path: "MelSpectrogram.mlmodelc")
        let decls = try parseBlobDecls(in: bundle.appending(path: "model.mil"))
        let blob = try MappedWeightBlob(url: bundle.appending(path: "weights/weight.bin"))
        let byName = Dictionary(uniqueKeysWithValues: decls.map { ($0.name, $0) })

        guard let conv0 = byName["expand_dims_1_to_fp16"],
              let conv1 = byName["expand_dims_2_to_fp16"],
              let filters = byName["mel_filters_to_fp16"]
        else {
            throw LoaderError.unsupportedMILLayout("MelSpectrogram")
        }

        let convReal = try blob.fp16Array(at: conv0.offsets[0], shape: [201, 400, 1])
        let convImag = try blob.fp16Array(at: conv1.offsets[0], shape: [201, 400, 1])
        let melFilters = try blob.fp16Array(at: filters.offsets[0], shape: [128, 201])
        let melFiltersT = melFilters.transposed(1, 0)
        eval(convReal, convImag, melFiltersT)
        return MelWeights(convReal: convReal, convImag: convImag, melFiltersT: melFiltersT)
    }

    static func loadEncoder(
        from modelDirectory: URL,
        config: QuantizationConfig = .defaultConfig
    ) throws -> EncoderWeights {
        let bundle = modelDirectory.appending(path: "AudioEncoder.mlmodelc")
        let decls = try parseBlobDecls(in: bundle.appending(path: "model.mil"))
        let blob = try MappedWeightBlob(url: bundle.appending(path: "weights/weight.bin"))

        guard decls.count >= 5 else {
            throw LoaderError.unsupportedMILLayout("AudioEncoder header")
        }
        // First 5 blobs: conv1 weight, conv1 bias, conv2 weight, conv2 bias, positional embedding
        let conv1W = try blob.fp16Array(at: decls[0].offsets[0], shape: [1280, 128, 3]).transposed(0, 2, 1)
        let conv1B = try blob.fp16Array(at: decls[1].offsets[0], shape: [1280])
        let conv2W = try blob.fp16Array(at: decls[2].offsets[0], shape: [1280, 1280, 3]).transposed(0, 2, 1)
        let conv2B = try blob.fp16Array(at: decls[3].offsets[0], shape: [1280])
        let posEmbed = try blob.fp16Array(at: decls[4].offsets[0], shape: [1280, 1500]).transposed(1, 0)
        eval(conv1W, conv1B, conv2W, conv2B, posEmbed)

        let indexed = try indexProjectionsAndLayerNorms(decls: decls)
        let numLayers = 32
        guard indexed.layerNorms.count == numLayers * 2 + 1 else {
            throw LoaderError.unsupportedMILLayout("AudioEncoder layer norms: \(indexed.layerNorms.count)")
        }

        var layers: [EncoderLayerWeights] = []
        layers.reserveCapacity(numLayers)
        var pendingEval: [MLXArray] = []

        for layer in 0..<numLayers {
            let prefix = "layers_\(layer)_"
            let selfLN = try loadLayerNorm(indexed.layerNorms[layer * 2], blob: blob)
            let q = try unpackProjection(indexed.projection(prefix + "self_attn_q_proj"), blob: blob)
            let k = try unpackProjection(indexed.projection(prefix + "self_attn_k_proj"), blob: blob)
            let v = try unpackProjection(indexed.projection(prefix + "self_attn_v_proj"), blob: blob)
            let qkv = makeFusedLinear(
                weights: [q.weight, k.weight, v.weight],
                biases: [q.bias, k.bias, v.bias],
                bits: config.encoderBits,
                groupSize: config.groupSize
            )
            let oRaw = try unpackProjection(indexed.projection(prefix + "self_attn_o_proj"), blob: blob)
            let oProj = makeLinear(weight: oRaw.weight, bias: oRaw.bias, bits: config.encoderBits, groupSize: config.groupSize)

            let finalLN = try loadLayerNorm(indexed.layerNorms[layer * 2 + 1], blob: blob)
            let fc1Raw = try unpackProjection(indexed.projection(prefix + "fc1"), blob: blob)
            let fc1 = makeLinear(weight: fc1Raw.weight, bias: fc1Raw.bias, bits: config.encoderBits, groupSize: config.groupSize)
            let fc2Raw = try unpackProjection(indexed.projection(prefix + "fc2"), blob: blob)
            let fc2 = makeLinear(weight: fc2Raw.weight, bias: fc2Raw.bias, bits: config.encoderBits, groupSize: config.groupSize)

            let encLayer = EncoderLayerWeights(
                selfAttnLN: selfLN, qkv: qkv, oProj: oProj,
                finalLN: finalLN, fc1: fc1, fc2: fc2
            )
            layers.append(encLayer)

            pendingEval.append(selfLN.weight)
            pendingEval.append(selfLN.bias)
            pendingEval.append(finalLN.weight)
            pendingEval.append(finalLN.bias)
            qkv.evalArrays(into: &pendingEval)
            oProj.evalArrays(into: &pendingEval)
            fc1.evalArrays(into: &pendingEval)
            fc2.evalArrays(into: &pendingEval)

            if (layer + 1) % 8 == 0 || layer == numLayers - 1 {
                eval(pendingEval)
                pendingEval.removeAll(keepingCapacity: true)
            }
        }

        let lnPost = try loadLayerNorm(indexed.layerNorms[numLayers * 2], blob: blob)
        eval(lnPost.weight, lnPost.bias)

        return EncoderWeights(
            conv1Weight: conv1W,
            conv1Bias: conv1B,
            conv2Weight: conv2W,
            conv2Bias: conv2B,
            posEmbed: posEmbed,
            layers: layers,
            lnPost: lnPost
        )
    }

    static func loadDecoder(
        from modelDirectory: URL,
        config: QuantizationConfig = .defaultConfig
    ) throws -> DecoderWeights {
        let bundle = modelDirectory.appending(path: "TextDecoder.mlmodelc")
        let decls = try parseBlobDecls(in: bundle.appending(path: "model.mil"))
        let blob = try MappedWeightBlob(url: bundle.appending(path: "weights/weight.bin"))
        let byName = Dictionary(uniqueKeysWithValues: decls.map { ($0.name, $0) })

        guard let embedTokensDecl = byName["embed_tokens_weight_to_fp16"],
              let embedPositionsDecl = byName["embed_positions_weight_to_fp16"]
        else {
            throw LoaderError.unsupportedMILLayout("TextDecoder embeddings")
        }

        let embedTokens = try blob.fp16Array(at: embedTokensDecl.offsets[0], shape: [51866, 1280])
        let embedPositions = try blob.fp16Array(at: embedPositionsDecl.offsets[0], shape: [448, 1280])
        let lmHead = makeLinear(
            weight: embedTokens,
            bias: nil,
            bits: config.lmHeadBits,
            groupSize: config.groupSize
        )
        var headEval: [MLXArray] = [embedTokens, embedPositions]
        lmHead.evalArrays(into: &headEval)
        eval(headEval)

        let indexed = try indexProjectionsAndLayerNorms(decls: decls)
        let numLayers = 32
        guard indexed.layerNorms.count == numLayers * 3 + 1 else {
            throw LoaderError.unsupportedMILLayout("TextDecoder layer norms: \(indexed.layerNorms.count)")
        }

        var layers: [DecoderLayerWeights] = []
        layers.reserveCapacity(numLayers)
        var pendingEval: [MLXArray] = []

        for layer in 0..<numLayers {
            let prefix = "layers_\(layer)_"
            let selfLN = try loadLayerNorm(indexed.layerNorms[layer * 3], blob: blob)
            let sq = try unpackProjection(indexed.projection(prefix + "self_attn_q_proj"), blob: blob)
            let sk = try unpackProjection(indexed.projection(prefix + "self_attn_k_proj"), blob: blob)
            let sv = try unpackProjection(indexed.projection(prefix + "self_attn_v_proj"), blob: blob)
            let selfQKV = makeFusedLinear(
                weights: [sq.weight, sk.weight, sv.weight],
                biases: [sq.bias, sk.bias, sv.bias],
                bits: config.decoderBits,
                groupSize: config.groupSize
            )
            let soRaw = try unpackProjection(indexed.projection(prefix + "self_attn_o_proj"), blob: blob)
            let selfO = makeLinear(weight: soRaw.weight, bias: soRaw.bias, bits: config.decoderBits, groupSize: config.groupSize)

            let crossLN = try loadLayerNorm(indexed.layerNorms[layer * 3 + 1], blob: blob)
            let cqRaw = try unpackProjection(indexed.projection(prefix + "encoder_attn_q_proj"), blob: blob)
            let crossQ = makeLinear(weight: cqRaw.weight, bias: cqRaw.bias, bits: config.decoderBits, groupSize: config.groupSize)
            let ck = try unpackProjection(indexed.projection(prefix + "encoder_attn_k_proj"), blob: blob)
            let cv = try unpackProjection(indexed.projection(prefix + "encoder_attn_v_proj"), blob: blob)
            let crossKV = makeFusedLinear(
                weights: [ck.weight, cv.weight],
                biases: [ck.bias, cv.bias],
                bits: config.decoderBits,
                groupSize: config.groupSize
            )
            let coRaw = try unpackProjection(indexed.projection(prefix + "encoder_attn_o_proj"), blob: blob)
            let crossO = makeLinear(weight: coRaw.weight, bias: coRaw.bias, bits: config.decoderBits, groupSize: config.groupSize)

            let finalLN = try loadLayerNorm(indexed.layerNorms[layer * 3 + 2], blob: blob)
            let fc1Raw = try unpackProjection(indexed.projection(prefix + "fc1"), blob: blob)
            let fc1 = makeLinear(weight: fc1Raw.weight, bias: fc1Raw.bias, bits: config.decoderBits, groupSize: config.groupSize)
            let fc2Raw = try unpackProjection(indexed.projection(prefix + "fc2"), blob: blob)
            let fc2 = makeLinear(weight: fc2Raw.weight, bias: fc2Raw.bias, bits: config.decoderBits, groupSize: config.groupSize)

            let decLayer = DecoderLayerWeights(
                selfAttnLN: selfLN,
                selfQKV: selfQKV,
                selfOProj: selfO,
                crossAttnLN: crossLN,
                crossQProj: crossQ,
                crossKV: crossKV,
                crossOProj: crossO,
                finalLN: finalLN,
                fc1: fc1,
                fc2: fc2
            )
            layers.append(decLayer)

            pendingEval.append(selfLN.weight)
            pendingEval.append(selfLN.bias)
            pendingEval.append(crossLN.weight)
            pendingEval.append(crossLN.bias)
            pendingEval.append(finalLN.weight)
            pendingEval.append(finalLN.bias)
            selfQKV.evalArrays(into: &pendingEval)
            selfO.evalArrays(into: &pendingEval)
            crossQ.evalArrays(into: &pendingEval)
            crossKV.evalArrays(into: &pendingEval)
            crossO.evalArrays(into: &pendingEval)
            fc1.evalArrays(into: &pendingEval)
            fc2.evalArrays(into: &pendingEval)

            if (layer + 1) % 8 == 0 || layer == numLayers - 1 {
                eval(pendingEval)
                pendingEval.removeAll(keepingCapacity: true)
            }
        }

        let lnPost = try loadLayerNorm(indexed.layerNorms[numLayers * 3], blob: blob)
        eval(lnPost.weight, lnPost.bias)

        return DecoderWeights(
            embedTokens: embedTokens,
            embedPositions: embedPositions,
            lmHead: lmHead,
            layers: layers,
            lnPost: lnPost
        )
    }

    // MARK: - Projection Reconstruction & Quantization

    private struct ProjectionSpec {
        let outDim: Int
        let inDim: Int
        let indicesOffset: UInt64
        let lutOffset: UInt64
        let lutSize: Int
        let biasOffset: UInt64?
        let loraRank: Int
        let loraAOffset: UInt64
        let loraBOffset: UInt64
    }

    private struct LayerNormSpec {
        let gammaOffset: UInt64
        let betaOffset: UInt64
    }

    private struct IndexedDecls {
        let projections: [String: ProjectionSpec]
        let layerNorms: [LayerNormSpec]

        func projection(_ key: String) throws -> ProjectionSpec {
            guard let spec = projections[key] else {
                throw LoaderError.unsupportedMILLayout("Missing projection \(key)")
            }
            return spec
        }
    }

    private static func loadLayerNorm(_ spec: LayerNormSpec, blob: MappedWeightBlob) throws -> LayerNormWeights {
        let gamma = try blob.fp16Array(at: spec.gammaOffset, shape: [1280])
        let beta = try blob.fp16Array(at: spec.betaOffset, shape: [1280])
        return LayerNormWeights(weight: gamma, bias: beta)
    }

    private static func unpackProjection(
        _ spec: ProjectionSpec,
        blob: MappedWeightBlob
    ) throws -> (weight: MLXArray, bias: MLXArray?) {
        let lut = try blob.fp16Array(at: spec.lutOffset, shape: [spec.lutSize])
        let baseWeight: MLXArray
        if spec.lutSize == 16 {
            let packed = try blob.uint8Array(at: spec.indicesOffset, shape: [spec.outDim, spec.inDim / 2])
            let lo = packed & UInt8(0x0F)
            let hi = packed >> UInt8(4)
            let indices = stacked([lo, hi], axis: -1).reshaped([spec.outDim, spec.inDim])
            baseWeight = lut[indices]
        } else if spec.lutSize == 64 {
            let numGroups = (spec.outDim * spec.inDim) / 4
            let packed = try blob.uint8Array(at: spec.indicesOffset, shape: [numGroups, 3]).asType(.uint32)
            let b0 = packed[0..., 0]
            let b1 = packed[0..., 1]
            let b2 = packed[0..., 2]
            let v = b0 | (b1 << UInt32(8)) | (b2 << UInt32(16))
            let i0 = (v & UInt32(0x3F)).asType(.uint8)
            let i1 = ((v >> UInt32(6)) & UInt32(0x3F)).asType(.uint8)
            let i2 = ((v >> UInt32(12)) & UInt32(0x3F)).asType(.uint8)
            let i3 = ((v >> UInt32(18)) & UInt32(0x3F)).asType(.uint8)
            let indices = stacked([i0, i1, i2, i3], axis: -1).reshaped([spec.outDim, spec.inDim])
            baseWeight = lut[indices]
        } else {
            throw LoaderError.unsupportedMILLayout("Unsupported LUT size \(spec.lutSize)")
        }

        let loraA = try blob.fp16Array(at: spec.loraAOffset, shape: [spec.loraRank, spec.inDim])
        let loraB = try blob.fp16Array(at: spec.loraBOffset, shape: [spec.outDim, spec.loraRank])
        let merged = baseWeight + matmul(loraB, loraA)

        let bias: MLXArray? = try spec.biasOffset.map { try blob.fp16Array(at: $0, shape: [spec.outDim]) }
        return (merged, bias)
    }

    private static func makeLinear(
        weight: MLXArray,
        bias: MLXArray?,
        bits: Int?,
        groupSize: Int
    ) -> Linear {
        if let bits {
            let (wq, scales, biases) = quantized(weight, groupSize: groupSize, bits: bits)
            return Linear(
                storage: .quantized(wq: wq, scales: scales, biases: biases, bits: bits, groupSize: groupSize),
                bias: bias
            )
        } else {
            return Linear(storage: .dense(wT: weight.transposed(1, 0)), bias: bias)
        }
    }

    private static func makeFusedLinear(
        weights: [MLXArray],
        biases: [MLXArray?],
        bits: Int?,
        groupSize: Int
    ) -> Linear {
        let fusedWeight = concatenated(weights, axis: 0)
        let fusedBias: MLXArray?
        if biases.contains(where: { $0 != nil }) {
            let fullBiases = zip(weights, biases).map { w, b in
                b ?? MLXArray.zeros([w.dim(0)], dtype: .float16)
            }
            fusedBias = concatenated(fullBiases, axis: 0)
        } else {
            fusedBias = nil
        }
        return makeLinear(weight: fusedWeight, bias: fusedBias, bits: bits, groupSize: groupSize)
    }

    // MARK: - Fast UTF-8 MIL Parser

    private struct BlobDecl {
        let name: String
        let shape: [Int]
        let isPalettized: Bool
        let offsets: [UInt64]
        let lutSize: Int
    }

    private static func indexProjectionsAndLayerNorms(decls: [BlobDecl]) throws -> IndexedDecls {
        var projections: [String: ProjectionSpec] = [:]
        var layerNorms: [LayerNormSpec] = []
        let byName = Dictionary(uniqueKeysWithValues: decls.map { ($0.name, $0) })

        var index = 0
        while index < decls.count {
            let d = decls[index]
            if d.name.contains("_gamma_"), index + 1 < decls.count, decls[index + 1].name.contains("_beta_") {
                layerNorms.append(LayerNormSpec(gammaOffset: d.offsets[0], betaOffset: decls[index + 1].offsets[0]))
                index += 2
                continue
            }
            if d.isPalettized, d.name.hasSuffix("_pretrained_weight_to_fp16_palettized") {
                let stem = String(d.name.dropLast("_pretrained_weight_to_fp16_palettized".count))
                let biasDecl = byName[stem + "_pretrained_bias_to_fp16"]
                let loraAName = stem + "_loraA_weight_to_fp16"
                guard let loraAIdx = decls[index...].firstIndex(where: { $0.name == loraAName }),
                      loraAIdx + 1 < decls.count
                else {
                    throw LoaderError.unsupportedMILLayout("Missing LoRA for \(stem)")
                }
                let loraADecl = decls[loraAIdx]
                let loraBDecl = decls[loraAIdx + 1]
                guard loraBDecl.name.contains("lora_out"), loraBDecl.name.contains("_weight_") else {
                    throw LoaderError.unsupportedMILLayout("Unexpected LoRA B \(loraBDecl.name) for \(stem)")
                }
                guard d.shape.count >= 2, d.offsets.count == 2, loraADecl.shape.count >= 2 else {
                    throw LoaderError.unsupportedMILLayout("Bad shapes for \(stem)")
                }
                projections[stem] = ProjectionSpec(
                    outDim: d.shape[0],
                    inDim: d.shape[1],
                    indicesOffset: d.offsets[0],
                    lutOffset: d.offsets[1],
                    lutSize: d.lutSize,
                    biasOffset: biasDecl?.offsets.first,
                    loraRank: loraADecl.shape[0],
                    loraAOffset: loraADecl.offsets[0],
                    loraBOffset: loraBDecl.offsets[0]
                )
            }
            index += 1
        }

        return IndexedDecls(projections: projections, layerNorms: layerNorms)
    }

    private static func parseBlobDecls(in milURL: URL) throws -> [BlobDecl] {
        guard FileManager.default.fileExists(atPath: milURL.path) else {
            throw LoaderError.missingFile(milURL.path)
        }
        let data = try Data(contentsOf: milURL, options: .mappedIfSafe)
        let needle = Array("BLOBFILE".utf8)
        let offsetKey = Array("offset = tensor<uint64, []>(".utf8)
        let lutKey = Array("lut = tensor<fp16, [".utf8)

        var decls: [BlobDecl] = []
        decls.reserveCapacity(1600)

        try data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            let count = rawBuf.count
            var lineStart = 0

            while lineStart < count {
                var lineEnd = lineStart
                if let nl = memchr(base + lineStart, Int32(UInt8(ascii: "\n")), count - lineStart) {
                    lineEnd = UnsafePointer(nl.assumingMemoryBound(to: UInt8.self)) - base
                } else {
                    lineEnd = count
                }
                let lineLen = lineEnd - lineStart
                if lineLen > 32,
                   memmem(base + lineStart, lineLen, needle, needle.count) != nil
                {
                    let lineSlice = UnsafeBufferPointer(start: base + lineStart, count: lineLen)
                    if let decl = parseBlobLine(lineSlice, offsetKey: offsetKey, lutKey: lutKey) {
                        decls.append(decl)
                    }
                }
                lineStart = lineEnd + 1
            }
        }
        return decls
    }

    private static func parseBlobLine(
        _ bytes: UnsafeBufferPointer<UInt8>,
        offsetKey: [UInt8],
        lutKey: [UInt8]
    ) -> BlobDecl? {
        guard let base = bytes.baseAddress else { return nil }
        let len = bytes.count

        // Find shape inside first `[` ... `]`
        guard let lbPtr = memchr(base, Int32(UInt8(ascii: "[")), len) else { return nil }
        let lb = UnsafePointer(lbPtr.assumingMemoryBound(to: UInt8.self)) - base
        guard let rbPtr = memchr(base + lb + 1, Int32(UInt8(ascii: "]")), len - lb - 1) else { return nil }
        let rb = UnsafePointer(rbPtr.assumingMemoryBound(to: UInt8.self)) - base

        var shape: [Int] = []
        var pos = lb + 1
        while pos < rb {
            while pos < rb && (bytes[pos] == UInt8(ascii: " ") || bytes[pos] == UInt8(ascii: ",")) { pos += 1 }
            guard pos < rb else { break }
            var val = 0
            while pos < rb && bytes[pos] >= UInt8(ascii: "0") && bytes[pos] <= UInt8(ascii: "9") {
                val = val * 10 + Int(bytes[pos] - UInt8(ascii: "0"))
                pos += 1
            }
            shape.append(val)
        }

        // Find name after `>`
        guard let gtPtr = memchr(base + rb + 1, Int32(UInt8(ascii: ">")), len - rb - 1) else { return nil }
        var nameStart = (UnsafePointer(gtPtr.assumingMemoryBound(to: UInt8.self)) - base) + 1
        while nameStart < len && bytes[nameStart] == UInt8(ascii: " ") { nameStart += 1 }
        var nameEnd = nameStart
        while nameEnd < len && bytes[nameEnd] != UInt8(ascii: " ") && bytes[nameEnd] != UInt8(ascii: "=") {
            nameEnd += 1
        }
        let name = String(decoding: UnsafeBufferPointer(start: base + nameStart, count: nameEnd - nameStart), as: UTF8.self)

        // Check if constexpr_lut_to_dense
        let lutPtr = memmem(base + nameEnd, len - nameEnd, lutKey, lutKey.count)
        let isPalettized = lutPtr != nil
        var lutSize = 0
        if let lutPtr {
            var p = (UnsafePointer(lutPtr.assumingMemoryBound(to: UInt8.self)) - base) + lutKey.count
            while p < len && bytes[p] >= UInt8(ascii: "0") && bytes[p] <= UInt8(ascii: "9") {
                lutSize = lutSize * 10 + Int(bytes[p] - UInt8(ascii: "0"))
                p += 1
            }
        }

        // Find all `offset = tensor<uint64, []>(DIGITS)`
        var offsets: [UInt64] = []
        var searchPos = nameEnd
        while searchPos < len,
              let hit = memmem(base + searchPos, len - searchPos, offsetKey, offsetKey.count)
        {
            var p = (UnsafePointer(hit.assumingMemoryBound(to: UInt8.self)) - base) + offsetKey.count
            var num: UInt64 = 0
            while p < len && bytes[p] >= UInt8(ascii: "0") && bytes[p] <= UInt8(ascii: "9") {
                num = num * 10 + UInt64(bytes[p] - UInt8(ascii: "0"))
                p += 1
            }
            offsets.append(num)
            searchPos = p
        }

        guard !offsets.isEmpty else { return nil }
        return BlobDecl(name: name, shape: shape, isPalettized: isPalettized, offsets: offsets, lutSize: lutSize)
    }

    // MARK: - Mapped Weight File Reader

    private final class MappedWeightBlob {
        private let data: Data

        init(url: URL) throws {
            guard FileManager.default.fileExists(atPath: url.path) else {
                throw LoaderError.missingFile(url.path)
            }
            self.data = try Data(contentsOf: url, options: .mappedIfSafe)
        }

        func fp16Array(at headerOffset: UInt64, shape: [Int]) throws -> MLXArray {
            let (dataOffset, byteSize) = try blobSlice(at: headerOffset)
            let expectedBytes = shape.reduce(1, *) * MemoryLayout<UInt16>.size
            guard byteSize == expectedBytes else {
                throw LoaderError.invalidBlobHeader(headerOffset)
            }
            return data.withUnsafeBytes { raw in
                let slice = UnsafeRawBufferPointer(start: raw.baseAddress!.advanced(by: dataOffset), count: byteSize)
                return MLXArray(slice, shape, type: UInt16.self).view(dtype: .float16)
            }
        }

        func uint8Array(at headerOffset: UInt64, shape: [Int]) throws -> MLXArray {
            let (dataOffset, byteSize) = try blobSlice(at: headerOffset)
            let expectedBytes = shape.reduce(1, *)
            guard byteSize == expectedBytes else {
                throw LoaderError.invalidBlobHeader(headerOffset)
            }
            return data.withUnsafeBytes { raw in
                let slice = UnsafeRawBufferPointer(start: raw.baseAddress!.advanced(by: dataOffset), count: byteSize)
                return MLXArray(slice, shape, type: UInt8.self)
            }
        }

        private func blobSlice(at headerOffset: UInt64) throws -> (dataOffset: Int, byteSize: Int) {
            let off = Int(headerOffset)
            guard off >= 0, off + 24 <= data.count else {
                throw LoaderError.invalidBlobHeader(headerOffset)
            }
            return try data.withUnsafeBytes { raw in
                let base = raw.baseAddress!.advanced(by: off)
                let sentinel = base.loadUnaligned(fromByteOffset: 0, as: UInt32.self)
                guard sentinel == 0xDEADBEEF else {
                    throw LoaderError.invalidBlobHeader(headerOffset)
                }
                let byteSize = Int(base.loadUnaligned(fromByteOffset: 8, as: UInt64.self))
                let dataOffset = Int(base.loadUnaligned(fromByteOffset: 16, as: UInt64.self))
                guard dataOffset >= 0, dataOffset + byteSize <= raw.count else {
                    throw LoaderError.invalidBlobHeader(headerOffset)
                }
                return (dataOffset, byteSize)
            }
        }
    }
}
