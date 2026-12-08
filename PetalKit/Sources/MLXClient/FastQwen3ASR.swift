import Foundation
import MLX
import MLXAudioSTT
import MLXNN
import Tokenizers

// MARK: - Fast Byte-Level BPE Tokenizer for Qwen3-ASR

/// Ultra-fast decode-oriented Qwen2/3 tokenizer.
/// Scans `vocab.json` raw UTF-8 bytes in ~3-5 ms with zero `String` allocations at load time,
/// decoding only the ~50-200 tokens actually emitted during transcription.
final class FastQwen3Tokenizer {
    private let vocabData: Data
    private let tokenRanges: [(offset: Int, length: Int)]
    private let addedTokens: [Int: String]
    private let modelDir: URL
    private var fallbackTokenizer: (any Tokenizers.Tokenizer)?

    private static let unicodeToByte: [UnicodeScalar: UInt8] = {
        var bs: [UInt8] = []
        bs.append(contentsOf: 33...126)
        bs.append(contentsOf: 161...172)
        bs.append(contentsOf: 174...255)
        var cs = bs.map { UInt32($0) }
        var n: UInt32 = 0
        for b in 0...255 {
            let byte = UInt8(b)
            if !bs.contains(byte) {
                bs.append(byte)
                cs.append(256 + n)
                n += 1
            }
        }
        var map: [UnicodeScalar: UInt8] = [:]
        map.reserveCapacity(256)
        for (b, c) in zip(bs, cs) {
            if let scalar = UnicodeScalar(c) {
                map[scalar] = b
            }
        }
        return map
    }()

    /// Slices the `"added_tokens": [...]` JSON array out of `tokenizer.json` without parsing the full multi-megabyte vocab map.
    private static func extractAddedTokensArray(from data: Data) -> Data? {
        let key = Data("\"added_tokens\"".utf8)
        guard let keyRange = data.range(of: key) else { return nil }
        return data.withUnsafeBytes { rawBuf -> Data? in
            guard let ptr = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return nil }
            let count = rawBuf.count
            var i = keyRange.upperBound
            while i < count && ptr[i] != 0x5B { i += 1 } // '['
            guard i < count else { return nil }
            let start = i
            var depth = 0
            var inString = false
            while i < count {
                let b = ptr[i]
                if inString {
                    if b == 0x5C { i += 2; continue } // '\\'
                    if b == 0x22 { inString = false }  // '"'
                } else {
                    if b == 0x22 { inString = true }
                    else if b == 0x5B { depth += 1 }
                    else if b == 0x5D {
                        depth -= 1
                        if depth == 0 {
                            return data.subdata(in: start ..< (i + 1))
                        }
                    }
                }
                i += 1
            }
            return nil
        }
    }

    init(modelDir: URL) throws {
        self.modelDir = modelDir
        let vocabURL = modelDir.appendingPathComponent("vocab.json")
        let tokenizerConfigURL = modelDir.appendingPathComponent("tokenizer_config.json")

        var loadedAdded: [Int: String] = [:]
        if FileManager.default.fileExists(atPath: tokenizerConfigURL.path),
           let cfgData = try? Data(contentsOf: tokenizerConfigURL),
           let cfgDict = try? JSONSerialization.jsonObject(with: cfgData) as? [String: Any],
           let decoderDict = cfgDict["added_tokens_decoder"] as? [String: Any] {
            for (k, v) in decoderDict {
                if let id = Int(k), let d = v as? [String: Any], let content = d["content"] as? String {
                    loadedAdded[id] = content
                }
            }
        }
        // transformers 5.x exports omit added_tokens_decoder from tokenizer_config.json and store added_tokens in tokenizer.json.
        if loadedAdded.isEmpty {
            let tokenizerURL = modelDir.appendingPathComponent("tokenizer.json")
            if let tokData = try? Data(contentsOf: tokenizerURL),
               let arraySlice = Self.extractAddedTokensArray(from: tokData),
               let addedList = try? JSONSerialization.jsonObject(with: arraySlice) as? [[String: Any]] {
                for entry in addedList {
                    if let id = entry["id"] as? Int, let content = entry["content"] as? String {
                        loadedAdded[id] = content
                    }
                }
            }
        }
        self.addedTokens = loadedAdded

        guard FileManager.default.fileExists(atPath: vocabURL.path) else {
            throw FastMLXError.tokenizerLoadFailed("vocab.json missing in \(modelDir.path)")
        }
        let data = try Data(contentsOf: vocabURL)
        self.vocabData = data

        // Single linear UTF-8 byte scan over flat JSON object `{ "tok": id, ... }`
        var ranges = [(Int, Int)](repeating: (0, 0), count: 152_000)
        var maxId = loadedAdded.keys.max() ?? 0

        data.withUnsafeBytes { rawBuf in
            guard let ptr = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return }
            let count = rawBuf.count
            var i = 0

            while i < count {
                // Find opening quote of next JSON string key
                while i < count && ptr[i] != 0x22 { i += 1 }
                guard i < count else { break }
                let strStart = i + 1
                i = strStart
                while i < count {
                    let b = ptr[i]
                    if b == 0x5C { // backslash escape
                        i += 2
                        continue
                    }
                    if b == 0x22 { break }
                    i += 1
                }
                guard i < count else { break }
                let strLen = i - strStart
                i += 1

                // Skip colon and whitespace until integer token ID
                while i < count && (ptr[i] < 0x30 || ptr[i] > 0x39) { i += 1 }
                guard i < count else { break }
                var id = 0
                while i < count && ptr[i] >= 0x30 && ptr[i] <= 0x39 {
                    id = id * 10 + Int(ptr[i] - 0x30)
                    i += 1
                }
                if id >= ranges.count {
                    ranges.append(contentsOf: repeatElement((0, 0), count: id - ranges.count + 1024))
                }
                ranges[id] = (strStart, strLen)
                if id > maxId { maxId = id }
            }
        }
        if ranges.count > maxId + 1 {
            ranges.removeLast(ranges.count - (maxId + 1))
        }
        self.tokenRanges = ranges
    }

    private func decodeJSONString(offset: Int, length: Int) -> String {
        guard length > 0 else { return "" }
        // Fast path: no backslash escapes in the raw JSON slice
        let hasEscape = vocabData.withUnsafeBytes { rawBuf -> Bool in
            guard let ptr = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return false }
            for i in offset..<(offset + length) where ptr[i] == 0x5C { return true }
            return false
        }
        if !hasEscape {
            return String(decoding: vocabData[offset..<(offset + length)], as: UTF8.self)
        }
        // Quoted JSON string decode handles \uXXXX + surrogate pairs exactly
        var quoted = Data(capacity: length + 2)
        quoted.append(0x22)
        quoted.append(vocabData[offset..<(offset + length)])
        quoted.append(0x22)
        return (try? JSONDecoder().decode(String.self, from: quoted)) ?? ""
    }

    func tokenId(for vocabPiece: String) -> Int? {
        // Rare path: only used when caller passes an explicit language override
        let needle = Array(vocabPiece.utf8)
        let nLen = needle.count
        for (id, range) in tokenRanges.enumerated() where range.length == nLen {
            let match = vocabData.withUnsafeBytes { rawBuf -> Bool in
                guard let ptr = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return false }
                for j in 0..<nLen where ptr[range.offset + j] != needle[j] { return false }
                return true
            }
            if match { return id }
        }
        return nil
    }

    func decode(tokens: [Int]) -> String {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(tokens.count * 4)
        let map = Self.unicodeToByte
        for id in tokens {
            guard id >= 0 else { continue }
            if let special = addedTokens[id] {
                bytes.append(contentsOf: special.utf8)
                continue
            }
            guard id < tokenRanges.count else { continue }
            let range = tokenRanges[id]
            let piece = decodeJSONString(offset: range.offset, length: range.length)
            for scalar in piece.unicodeScalars {
                if let b = map[scalar] {
                    bytes.append(b)
                } else {
                    bytes.append(contentsOf: String(scalar).utf8)
                }
            }
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    func encodeFallback(_ text: String) async throws -> [Int] {
        if let tok = fallbackTokenizer {
            return tok.encode(text: text)
        }
        let tok = try await AutoTokenizer.from(modelFolder: modelDir)
        fallbackTokenizer = tok
        return tok.encode(text: text)
    }
}

// MARK: - Qwen3 Audio Encoder (Native BF16 + Fused QKV + Compiled Norms/GELU)

private struct FastQwen3EncoderLayer {
    let selfAttnLNWeight: MLXArray
    let selfAttnLNBias: MLXArray
    let qkvProj: FastLinear
    let outProj: FastLinear
    let finalLNWeight: MLXArray
    let finalLNBias: MLXArray
    let fc1: FastLinear
    let fc2: FastLinear
    let numHeads: Int
    let headDim: Int
    let embedDim: Int
    let scale: Float

    var arrays: [MLXArray] {
        var all = [selfAttnLNWeight, selfAttnLNBias, finalLNWeight, finalLNBias]
        all.append(contentsOf: qkvProj.arrays)
        all.append(contentsOf: outProj.arrays)
        all.append(contentsOf: fc1.arrays)
        all.append(contentsOf: fc2.arrays)
        return all
    }

    @inline(__always)
    func forward(
        _ x: MLXArray,
        preNormed: MLXArray,
        mask: MLXFast.ScaledDotProductAttentionMaskMode = .none,
        nextLNWeight: MLXArray,
        nextLNBias: MLXArray
    ) -> (residual: MLXArray, nextNormed: MLXArray) {
        let B = x.dim(0)
        let L = x.dim(1)
        let qkv = qkvProj(preNormed)
        let q = qkv[0..., 0..., 0..<embedDim]
            .reshaped(B, L, numHeads, headDim)
            .transposed(0, 2, 1, 3)
        let k = qkv[0..., 0..., embedDim..<(2 * embedDim)]
            .reshaped(B, L, numHeads, headDim)
            .transposed(0, 2, 1, 3)
        let v = qkv[0..., 0..., (2 * embedDim)..<(3 * embedDim)]
            .reshaped(B, L, numHeads, headDim)
            .transposed(0, 2, 1, 3)

        let attn = MLXFast.scaledDotProductAttention(
            queries: q, keys: k, values: v, scale: scale, mask: mask
        ).transposed(0, 2, 1, 3).reshaped(B, L, embedDim)

        let attnOut = outProj(attn)
        let mid = compiledAddLayerNorm1e5([x, attnOut, finalLNWeight, finalLNBias])
        let ffn = fc2(compiledGelu(fc1(mid[1])))
        let end = compiledAddLayerNorm1e5([mid[0], ffn, nextLNWeight, nextLNBias])
        return (end[0], end[1])
    }
}

private final class FastQwen3AudioEncoder {
    let nWindow: Int
    let nWindowInfer: Int
    let dModel: Int
    let dtype: DType

    let conv1W: MLXArray, conv1B: MLXArray
    let conv2W: MLXArray, conv2B: MLXArray
    let conv3W: MLXArray, conv3B: MLXArray
    let convOut: FastLinear
    let posEmb: MLXArray
    let layers: [FastQwen3EncoderLayer]
    let lnPostW: MLXArray, lnPostB: MLXArray
    let proj1: FastLinear
    let proj2: FastLinear

    init(config: Qwen3AudioEncoderConfig, weights: [String: MLXArray]) throws {
        self.nWindow = config.nWindow
        self.nWindowInfer = config.nWindowInfer
        self.dModel = config.dModel

        func req(_ key: String) throws -> MLXArray {
            guard let w = weights[key] else { throw FastMLXError.missingWeight(key) }
            return w
        }

        self.conv1W = try req("audio_tower.conv2d1.weight")
        self.conv1B = try req("audio_tower.conv2d1.bias")
        self.conv2W = try req("audio_tower.conv2d2.weight")
        self.conv2B = try req("audio_tower.conv2d2.bias")
        self.conv3W = try req("audio_tower.conv2d3.weight")
        self.conv3B = try req("audio_tower.conv2d3.bias")
        self.dtype = conv1W.dtype

        self.convOut = try FastLinear.load(prefix: "audio_tower.conv_out", from: weights, groupSize: 64, bits: 8, mode: .affine)

        // Precompute sinusoidal positional embedding directly in encoder weight dtype (bfloat16)
        let channels = config.dModel
        let logInc = log(Float(10000.0)) / Float(channels / 2 - 1)
        let invTimescales = MLX.exp(-logInc * MLXArray(0..<(channels / 2)).asType(.float32))
        let positions = MLXArray(0..<config.maxSourcePositions).asType(.float32).reshaped(-1, 1)
        let scaledTime = positions * invTimescales.reshaped(1, -1)
        self.posEmb = MLX.concatenated([MLX.sin(scaledTime), MLX.cos(scaledTime)], axis: 1).asType(dtype)

        let numHeads = config.encoderAttentionHeads
        let headDim = config.dModel / numHeads
        let scale = pow(Float(headDim), -0.5)

        var builtLayers: [FastQwen3EncoderLayer] = []
        builtLayers.reserveCapacity(config.encoderLayers)
        for i in 0..<config.encoderLayers {
            let p = "audio_tower.layers.\(i)"
            let q = try FastLinear.load(prefix: "\(p).self_attn.q_proj", from: weights, groupSize: 64, bits: 8, mode: .affine)
            let k = try FastLinear.load(prefix: "\(p).self_attn.k_proj", from: weights, groupSize: 64, bits: 8, mode: .affine)
            let v = try FastLinear.load(prefix: "\(p).self_attn.v_proj", from: weights, groupSize: 64, bits: 8, mode: .affine)
            let qkv = try FastLinear.fuse([q, k, v])
            let outProj = try FastLinear.load(prefix: "\(p).self_attn.out_proj", from: weights, groupSize: 64, bits: 8, mode: .affine)
            let fc1 = try FastLinear.load(prefix: "\(p).fc1", from: weights, groupSize: 64, bits: 8, mode: .affine)
            let fc2 = try FastLinear.load(prefix: "\(p).fc2", from: weights, groupSize: 64, bits: 8, mode: .affine)
            builtLayers.append(FastQwen3EncoderLayer(
                selfAttnLNWeight: try req("\(p).self_attn_layer_norm.weight"),
                selfAttnLNBias: try req("\(p).self_attn_layer_norm.bias"),
                qkvProj: qkv,
                outProj: outProj,
                finalLNWeight: try req("\(p).final_layer_norm.weight"),
                finalLNBias: try req("\(p).final_layer_norm.bias"),
                fc1: fc1,
                fc2: fc2,
                numHeads: numHeads,
                headDim: headDim,
                embedDim: config.dModel,
                scale: scale
            ))
        }
        self.layers = builtLayers
        self.lnPostW = try req("audio_tower.ln_post.weight")
        self.lnPostB = try req("audio_tower.ln_post.bias")
        self.proj1 = try FastLinear.load(prefix: "audio_tower.proj1", from: weights, groupSize: 64, bits: 8, mode: .affine)
        self.proj2 = try FastLinear.load(prefix: "audio_tower.proj2", from: weights, groupSize: 64, bits: 8, mode: .affine)
    }

    var materializedArrays: [MLXArray] {
        var all: [MLXArray] = [conv1W, conv1B, conv2W, conv2B, conv3W, conv3B, posEmb, lnPostW, lnPostB]
        all.append(contentsOf: convOut.arrays)
        for layer in layers { all.append(contentsOf: layer.arrays) }
        all.append(contentsOf: proj1.arrays)
        all.append(contentsOf: proj2.arrays)
        return all
    }

    private func runTransformerBatch(
        _ batchIn: MLXArray,
        mask: MLXFast.ScaledDotProductAttentionMaskMode = .none
    ) -> MLXArray {
        var residual = batchIn
        var normed = MLXFast.layerNorm(residual, weight: layers[0].selfAttnLNWeight, bias: layers[0].selfAttnLNBias, eps: 1e-5)
        let lastIdx = layers.count - 1
        for i in 0..<layers.count {
            let nextW = (i < lastIdx) ? layers[i + 1].selfAttnLNWeight : lnPostW
            let nextB = (i < lastIdx) ? layers[i + 1].selfAttnLNBias : lnPostB
            let out = layers[i].forward(residual, preNormed: normed, mask: mask, nextLNWeight: nextW, nextLNBias: nextB)
            residual = out.residual
            normed = out.nextNormed
        }
        return normed
    }

    /// Batch-encode multiple chunks' mel spectrograms `[numFrames_b, nMels]` together:
    /// runs a single batched Conv2d pass across all chunks and a single batched 24-layer
    /// transformer pass across all full 104-token windows (100% bit-exact with single-chunk encode).
    func encodeBatch(_ melSpecs: [MLXArray]) -> [MLXArray] {
        if melSpecs.count == 1 {
            return [encode(melFrames: melSpecs[0])]
        }

        let chunkSize = nWindow * 2  // 100
        let chunksPerWindow = max(1, nWindowInfer / chunkSize)
        var allPaddedConvChunks: [MLXArray] = []
        var chunkCountsPerItem: [Int] = []
        var lastValidLens: [Int] = []
        chunkCountsPerItem.reserveCapacity(melSpecs.count)
        lastValidLens.reserveCapacity(melSpecs.count)

        for melFrames in melSpecs {
            let nFrames = melFrames.dim(0)
            let nMels = melFrames.dim(1)
            let feat = melFrames.asType(dtype).transposed(1, 0)  // [nMels, nFrames]
            let numChunks = (nFrames + chunkSize - 1) / chunkSize
            let padFrames = numChunks * chunkSize - nFrames
            let paddedFeat = padFrames > 0
                ? MLX.padded(feat, widths: [IntOrPair((0, 0)), IntOrPair((0, padFrames))])
                : feat
            let convChunks = paddedFeat
                .reshaped(nMels, numChunks, chunkSize)
                .transposed(1, 0, 2)
                .expandedDimensions(axis: -1)  // [numChunks, nMels, chunkSize, 1]
            allPaddedConvChunks.append(convChunks)
            chunkCountsPerItem.append(numChunks)

            let remainder = nFrames % chunkSize
            let lastIn = remainder == 0 ? chunkSize : remainder
            lastValidLens.append((0..<3).reduce(lastIn) { len, _ in (len + 1) / 2 })
        }

        // Single batched Conv2d stem across ALL audio chunks
        var x = MLX.concatenated(allPaddedConvChunks, axis: 0)
        let totalConvChunks = x.dim(0)
        x = compiledGelu(MLX.conv2d(x, conv1W, stride: .init((2, 2)), padding: .init((1, 1))) + conv1B)
        x = compiledGelu(MLX.conv2d(x, conv2W, stride: .init((2, 2)), padding: .init((1, 1))) + conv2B)
        x = compiledGelu(MLX.conv2d(x, conv3W, stride: .init((2, 2)), padding: .init((1, 1))) + conv3B)

        let f = x.dim(1)
        let t = x.dim(2)
        let c = x.dim(3)
        x = x.transposed(0, 2, 3, 1).reshaped(totalConvChunks, t, c * f)
        x = convOut(x) + posEmb[0..<t].expandedDimensions(axis: 0)

        // Extract per-item valid sequences and group all windows by exact length for batched Transformer
        let fullWindowTokens = chunksPerWindow * t  // 104
        var windowsByLen: [Int: [(item: Int, winIdx: Int, data: MLXArray)]] = [:]
        var itemWindowCounts = [Int](repeating: 0, count: melSpecs.count)

        var convOffset = 0
        for itemIdx in 0..<melSpecs.count {
            let numChunks = chunkCountsPerItem[itemIdx]
            let lastValid = lastValidLens[itemIdx]
            let itemX = x[convOffset..<(convOffset + numChunks)]
            convOffset += numChunks

            let hiddenStates: MLXArray
            if lastValid == t {
                hiddenStates = itemX.reshaped(numChunks * t, dModel)
            } else if numChunks == 1 {
                hiddenStates = itemX[0, 0..<lastValid, 0...]
            } else {
                let prefix = itemX[0..<(numChunks - 1)].reshaped((numChunks - 1) * t, dModel)
                let tail = itemX[numChunks - 1, 0..<lastValid, 0...]
                hiddenStates = MLX.concatenated([prefix, tail], axis: 0)
            }

            let totalTokens = hiddenStates.dim(0)
            var wStart = 0
            var wIdx = 0
            while wStart < totalTokens {
                let wEnd = min(wStart + fullWindowTokens, totalTokens)
                let wLen = wEnd - wStart
                windowsByLen[wLen, default: []].append((item: itemIdx, winIdx: wIdx, data: hiddenStates[wStart..<wEnd]))
                wStart = wEnd
                wIdx += 1
            }
            itemWindowCounts[itemIdx] = wIdx
        }

        // Process each length group in one batched 24-layer Transformer pass + proj1/proj2
        var perItemWindows = itemWindowCounts.map { [MLXArray?](repeating: nil, count: $0) }
        for (_, group) in windowsByLen {
            let batch = MLX.stacked(group.map(\.data), axis: 0)  // [G, wLen, dModel]
            var out = runTransformerBatch(batch)
            out = proj2(compiledGelu(proj1(out)))  // [G, wLen, outputDim]
            for (j, entry) in group.enumerated() {
                perItemWindows[entry.item][entry.winIdx] = out[j]
            }
        }

        return perItemWindows.map { wins in
            let valid = wins.compactMap { $0 }
            return valid.count == 1 ? valid[0] : MLX.concatenated(valid, axis: 0)
        }
    }

    /// Encode mel spectrogram `[numFrames, nMels]` directly in native encoder dtype (BF16).
    /// Returns `[numTokens, outputDim]`.
    func encode(melFrames: MLXArray) -> MLXArray {
        let nFrames = melFrames.dim(0)
        let nMels = melFrames.dim(1)
        let chunkSize = nWindow * 2  // 100

        // Cast mel spectrogram to BF16 once before Conv2d (eliminates F32 promotion across the entire encoder).
        let feat = melFrames.asType(dtype).transposed(1, 0)  // [nMels, nFrames]
        let numChunks = (nFrames + chunkSize - 1) / chunkSize
        let totalPaddedFrames = numChunks * chunkSize
        let padFrames = totalPaddedFrames - nFrames
        let paddedFeat: MLXArray
        if padFrames > 0 {
            paddedFeat = MLX.padded(feat, widths: [IntOrPair((0, 0)), IntOrPair((0, padFrames))])
        } else {
            paddedFeat = feat
        }

        // Zero-copy reshape into [numChunks, nMels, chunkSize, 1]
        var x = paddedFeat
            .reshaped(nMels, numChunks, chunkSize)
            .transposed(1, 0, 2)
            .expandedDimensions(axis: -1)

        // 3x Conv2d stride 2, padding 1 + bias + GELU
        x = compiledGelu(MLX.conv2d(x, conv1W, stride: .init((2, 2)), padding: .init((1, 1))) + conv1B)
        x = compiledGelu(MLX.conv2d(x, conv2W, stride: .init((2, 2)), padding: .init((1, 1))) + conv2B)
        x = compiledGelu(MLX.conv2d(x, conv3W, stride: .init((2, 2)), padding: .init((1, 1))) + conv3B)

        // [numChunks, f, t, c] -> [numChunks, t, c*f]
        let f = x.dim(1)
        let t = x.dim(2)
        let c = x.dim(3)
        x = x.transposed(0, 2, 3, 1).reshaped(numChunks, t, c * f)
        x = convOut(x) + posEmb[0..<t].expandedDimensions(axis: 0)

        // Valid lengths per chunk: all chunks except possibly the last have full length `t` (13).
        let remainder = nFrames % chunkSize
        let lastChunkInputLen = remainder == 0 ? chunkSize : remainder
        let lastValidLen = (0..<3).reduce(lastChunkInputLen) { len, _ in (len + 1) / 2 }

        let hiddenStates: MLXArray
        if lastValidLen == t {
            hiddenStates = x.reshaped(numChunks * t, dModel)
        } else if numChunks == 1 {
            hiddenStates = x[0, 0..<lastValidLen, 0...]
        } else {
            let prefix = x[0..<(numChunks - 1)].reshaped((numChunks - 1) * t, dModel)
            let tail = x[numChunks - 1, 0..<lastValidLen, 0...]
            hiddenStates = MLX.concatenated([prefix, tail], axis: 0)
        }

        let totalTokens = hiddenStates.dim(0)
        let chunksPerWindow = max(1, nWindowInfer / chunkSize)
        let fullWindowTokens = chunksPerWindow * t  // 8 * 13 = 104
        let numFullWindows = totalTokens / fullWindowTokens
        let tailTokens = totalTokens % fullWindowTokens

        var out: MLXArray
        if tailTokens == 0 {
            let fullBatch = hiddenStates.reshaped(numFullWindows, fullWindowTokens, dModel)
            out = runTransformerBatch(fullBatch).reshaped(totalTokens, dModel)
        } else if numFullWindows == 0 {
            let tailBatch = hiddenStates.expandedDimensions(axis: 0)
            out = runTransformerBatch(tailBatch).squeezed(axis: 0)
        } else {
            // Unify full + tail windows into one batched 24-layer pass with a boolean key mask
            // so padded tail positions receive zero attention weight without reading encoder weights twice.
            let numWindows = numFullWindows + 1
            let padTokens = fullWindowTokens - tailTokens
            let paddedHidden = MLX.padded(
                hiddenStates,
                widths: [IntOrPair((0, padTokens)), IntOrPair((0, 0))]
            ).reshaped(numWindows, fullWindowTokens, dModel)
            let validLens = MLXArray(
                Array(repeating: Int32(fullWindowTokens), count: numFullWindows) + [Int32(tailTokens)]
            ).reshaped(numWindows, 1, 1, 1)
            let kPos = MLXArray(Int32(0)..<Int32(fullWindowTokens)).reshaped(1, 1, 1, fullWindowTokens)
            let keyMask = kPos .< validLens

            let encoded = runTransformerBatch(paddedHidden, mask: .array(keyMask))
            out = encoded.reshaped(numWindows * fullWindowTokens, dModel)[0..<totalTokens]
        }

        // Post-processing (ln_post was already fused into the final encoder layer's residual+LayerNorm!)
        out = compiledGelu(proj1(out))
        return proj2(out)
    }
}

// MARK: - Qwen3 Text Decoder (Fused QKV + Fused Gate/Up + Fused Add+RMSNorm + Compiled Micro-ops)

private struct FastQwen3DecoderLayer: @unchecked Sendable {
    let inputNormW: MLXArray
    let qkvProj: FastLinear
    let qNormW: MLXArray
    let kNormW: MLXArray
    let oProj: FastLinear
    let postNormW: MLXArray
    let gateUpProj: FastLinear
    let downProj: FastLinear

    let numHeads: Int
    let numKvHeads: Int
    let headDim: Int
    let qDim: Int
    let kvDim: Int
    let scale: Float
    let ropeTheta: Float
    let eps: Float

    var arrays: [MLXArray] {
        var all = [inputNormW, qNormW, kNormW, postNormW]
        all.append(contentsOf: qkvProj.arrays)
        all.append(contentsOf: oProj.arrays)
        all.append(contentsOf: gateUpProj.arrays)
        all.append(contentsOf: downProj.arrays)
        return all
    }

    @inline(__always)
    func forward(
        residual: MLXArray,
        normed: MLXArray,
        mask: MLXFast.ScaledDotProductAttentionMaskMode,
        cache: FastKVCache,
        ropeOffset: MLXArray? = nil,
        nextNormW: MLXArray
    ) -> (residual: MLXArray, nextNormed: MLXArray) {
        let qkvParts = MLX.split(qkvProj(normed), indices: [qDim, qDim + kvDim], axis: -1)
        var q = MLX.unflatten(qkvParts[0], axis: -1, shape: [numHeads, headDim])
        var k = MLX.unflatten(qkvParts[1], axis: -1, shape: [numKvHeads, headDim])
        let v = MLX.unflatten(qkvParts[2], axis: -1, shape: [numKvHeads, headDim]).transposed(0, 2, 1, 3)

        q = MLXFast.rmsNorm(q, weight: qNormW, eps: eps).transposed(0, 2, 1, 3)
        k = MLXFast.rmsNorm(k, weight: kNormW, eps: eps).transposed(0, 2, 1, 3)

        if let ropeOffset {
            q = MLXFast.RoPE(q, dimensions: headDim, traditional: false, base: ropeTheta, scale: 1.0, offset: ropeOffset)
            k = MLXFast.RoPE(k, dimensions: headDim, traditional: false, base: ropeTheta, scale: 1.0, offset: ropeOffset)
        } else {
            let offset = cache.offset
            q = MLXFast.RoPE(q, dimensions: headDim, traditional: false, base: ropeTheta, scale: 1.0, offset: offset)
            k = MLXFast.RoPE(k, dimensions: headDim, traditional: false, base: ropeTheta, scale: 1.0, offset: offset)
        }

        let (kFull, vFull) = cache.update(keys: k, values: v)
        let attnOut = MLXFast.scaledDotProductAttention(
            queries: q, keys: kFull, values: vFull, scale: scale, mask: mask
        ).transposed(0, 2, 1, 3).flattened(start: 2, end: 3)

        let oOut = oProj(attnOut)
        let mid = compiledAddRMSNorm1e6([residual, oOut, postNormW])
        let mlpOut = downProj(compiledSwiGLUSplit(gateUpProj(mid[1])))
        let end = compiledAddRMSNorm1e6([mid[0], mlpOut, nextNormW])
        return (end[0], end[1])
    }

    @inline(__always)
    func forwardPrefill(
        residual: MLXArray,
        normed: MLXArray,
        nextNormW: MLXArray
    ) -> (residual: MLXArray, nextNormed: MLXArray, k: MLXArray, v: MLXArray) {
        let qkvParts = MLX.split(qkvProj(normed), indices: [qDim, qDim + kvDim], axis: -1)
        var q = MLX.unflatten(qkvParts[0], axis: -1, shape: [numHeads, headDim])
        var k = MLX.unflatten(qkvParts[1], axis: -1, shape: [numKvHeads, headDim])
        let v = MLX.unflatten(qkvParts[2], axis: -1, shape: [numKvHeads, headDim]).transposed(0, 2, 1, 3)

        q = MLXFast.rmsNorm(q, weight: qNormW, eps: eps).transposed(0, 2, 1, 3)
        k = MLXFast.rmsNorm(k, weight: kNormW, eps: eps).transposed(0, 2, 1, 3)

        q = MLXFast.RoPE(q, dimensions: headDim, traditional: false, base: ropeTheta, scale: 1.0, offset: 0)
        k = MLXFast.RoPE(k, dimensions: headDim, traditional: false, base: ropeTheta, scale: 1.0, offset: 0)

        let attnOut = MLXFast.scaledDotProductAttention(
            queries: q, keys: k, values: v, scale: scale, mask: .causal
        ).transposed(0, 2, 1, 3).flattened(start: 2, end: 3)

        let oOut = oProj(attnOut)
        let mid = compiledAddRMSNorm1e6([residual, oOut, postNormW])
        let mlpOut = downProj(compiledSwiGLUSplit(gateUpProj(mid[1])))
        let end = compiledAddRMSNorm1e6([mid[0], mlpOut, nextNormW])
        return (end[0], end[1], k, v)
    }
}

// MARK: - FastQwen3ASREngine

final class FastQwen3ASREngine: @unchecked Sendable {
    let config: Qwen3ASRConfig
    private let melFrontend: FastMelFrontend
    private let audioEncoder: FastQwen3AudioEncoder
    private let embedTokens: FastEmbedding
    private let layers: [FastQwen3DecoderLayer]
    private let finalNormW: MLXArray
    private let lmHead: FastLinear?
    private let tokenizer: FastQwen3Tokenizer

    // Precomputed prompt embeddings for the default no-context, auto-language case
    private let defaultPrefixEmbeds: MLXArray
    private let defaultSuffixEmbeds: MLXArray
    private let defaultPrefixLen: Int
    private let defaultSuffixLen: Int

    // Compiled L=1 decode segments (entry -> N-1 bridges -> exit) with static shapes
    private let compiledEntry: @Sendable ([MLXArray]) -> [MLXArray]
    private let compiledBridges: [@Sendable ([MLXArray]) -> [MLXArray]]
    private let compiledExit: @Sendable ([MLXArray]) -> [MLXArray]

    private let eosTokens: Set<Int> = [151645, 151643]
    private let wiredTicket: WiredMemoryTicket

    private static let languageAliases: [String: String] = [
        "zh": "Chinese", "chinese": "Chinese", "mandarin": "Chinese",
        "yue": "Cantonese", "cantonese": "Cantonese",
        "en": "English", "english": "English",
        "de": "German", "german": "German",
        "es": "Spanish", "spanish": "Spanish",
        "fr": "French", "french": "French",
        "it": "Italian", "italian": "Italian",
        "pt": "Portuguese", "portuguese": "Portuguese",
        "ru": "Russian", "russian": "Russian",
        "ko": "Korean", "korean": "Korean",
        "ja": "Japanese", "japanese": "Japanese",
    ]

    init(modelDir: URL) throws {
        let configData = try Data(contentsOf: modelDir.appendingPathComponent("config.json"))
        let config = try JSONDecoder().decode(Qwen3ASRConfig.self, from: configData)
        self.config = config

        let quant = config.perLayerQuantization?.quantization
        let groupSize = quant?.groupSize ?? 64
        let bits = quant?.bits ?? 8
        let mode = quant?.mode ?? .affine

        self.tokenizer = try FastQwen3Tokenizer(modelDir: modelDir)
        self.melFrontend = FastMelFrontend(
            sampleRate: 16000, nFft: 400, hopLength: 160, nMels: config.audioConfig.numMelBins
        )

        // Load safetensors
        let files = try FileManager.default.contentsOfDirectory(at: modelDir, includingPropertiesForKeys: nil)
        let safetensors = files.filter { $0.pathExtension == "safetensors" }
        var rawWeights: [String: MLXArray] = [:]
        var totalFileBytes: Int = 0
        for file in safetensors {
            if let size = (try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize {
                totalFileBytes += size
            }
            let shard = try MLX.loadArrays(url: file)
            rawWeights.merge(shard) { _, new in new }
        }

        // Sanitize weight keys
        let isFormatted = !rawWeights.keys.contains { $0.hasPrefix("thinker.") }
        var weights: [String: MLXArray] = [:]
        weights.reserveCapacity(rawWeights.count)
        for (key, value) in rawWeights {
            var newKey = key
            if newKey.hasPrefix("thinker.") {
                newKey = String(newKey.dropFirst("thinker.".count))
            }
            if config.textConfig.tieWordEmbeddings && newKey == "lm_head.weight" {
                continue
            }
            var v = value
            if !isFormatted && newKey.contains("conv2d") && newKey.contains("weight") && v.ndim == 4 {
                v = v.transposed(0, 2, 3, 1)
            }
            weights[newKey] = v
        }

        self.audioEncoder = try FastQwen3AudioEncoder(config: config.audioConfig, weights: weights)
        self.embedTokens = try FastEmbedding.load(
            prefix: "model.embed_tokens", from: weights, groupSize: groupSize, bits: bits, mode: mode
        )

        let tc = config.textConfig
        let qDim = tc.numAttentionHeads * tc.headDim
        let kvDim = tc.numKeyValueHeads * tc.headDim
        let scale = pow(Float(tc.headDim), -0.5)

        var builtLayers: [FastQwen3DecoderLayer] = []
        builtLayers.reserveCapacity(tc.numHiddenLayers)
        for i in 0..<tc.numHiddenLayers {
            let p = "model.layers.\(i)"
            guard let inNorm = weights["\(p).input_layernorm.weight"],
                  let postNorm = weights["\(p).post_attention_layernorm.weight"],
                  let qNorm = weights["\(p).self_attn.q_norm.weight"],
                  let kNorm = weights["\(p).self_attn.k_norm.weight"]
            else {
                throw FastMLXError.missingWeight("\(p) norm")
            }
            let qP = try FastLinear.load(prefix: "\(p).self_attn.q_proj", from: weights, groupSize: groupSize, bits: bits, mode: mode)
            let kP = try FastLinear.load(prefix: "\(p).self_attn.k_proj", from: weights, groupSize: groupSize, bits: bits, mode: mode)
            let vP = try FastLinear.load(prefix: "\(p).self_attn.v_proj", from: weights, groupSize: groupSize, bits: bits, mode: mode)
            let qkvP = try FastLinear.fuse([qP, kP, vP])
            let oP = try FastLinear.load(prefix: "\(p).self_attn.o_proj", from: weights, groupSize: groupSize, bits: bits, mode: mode)

            let gateP = try FastLinear.load(prefix: "\(p).mlp.gate_proj", from: weights, groupSize: groupSize, bits: bits, mode: mode)
            let upP = try FastLinear.load(prefix: "\(p).mlp.up_proj", from: weights, groupSize: groupSize, bits: bits, mode: mode)
            let gateUpP = try FastLinear.fuse([gateP, upP])
            let downP = try FastLinear.load(prefix: "\(p).mlp.down_proj", from: weights, groupSize: groupSize, bits: bits, mode: mode)

            builtLayers.append(FastQwen3DecoderLayer(
                inputNormW: inNorm,
                qkvProj: qkvP,
                qNormW: qNorm,
                kNormW: kNorm,
                oProj: oP,
                postNormW: postNorm,
                gateUpProj: gateUpP,
                downProj: downP,
                numHeads: tc.numAttentionHeads,
                numKvHeads: tc.numKeyValueHeads,
                headDim: tc.headDim,
                qDim: qDim,
                kvDim: kvDim,
                scale: scale,
                ropeTheta: tc.ropeTheta,
                eps: tc.rmsNormEps
            ))
        }
        self.layers = builtLayers

        guard let normW = weights["model.norm.weight"] else {
            throw FastMLXError.missingWeight("model.norm.weight")
        }
        self.finalNormW = normW
        if tc.tieWordEmbeddings {
            self.lmHead = nil
        } else {
            self.lmHead = try FastLinear.load(prefix: "lm_head", from: weights, groupSize: groupSize, bits: bits, mode: mode)
        }

        // Precompute default prompt prefix & suffix embeddings once:
        // <|im_start|>system\n<|im_end|>\n<|im_start|>user\n<|audio_start|>
        let prefixIds: [Int32] = [151644, 8948, 198, 151645, 198, 151644, 872, 198, Int32(config.audioStartTokenId)]
        // <|audio_end|><|im_end|>\n<|im_start|>assistant\n
        let suffixIds: [Int32] = [Int32(config.audioEndTokenId), 151645, 198, 151644, 77091, 198]
        self.defaultPrefixLen = prefixIds.count
        self.defaultSuffixLen = suffixIds.count
        self.defaultPrefixEmbeds = embedTokens.embed(MLXArray(prefixIds).expandedDimensions(axis: 0))
        self.defaultSuffixEmbeds = embedTokens.embed(MLXArray(suffixIds).expandedDimensions(axis: 0))

        self.wiredTicket = MLXMemoryTuning.makeWiredTicket(bytes: totalFileBytes + 512 * 1024 * 1024)

        // Materialize all loaded weights upfront so compiled graphs capture evaluated constants.
        var toEval: [MLXArray] = [finalNormW, defaultPrefixEmbeds, defaultSuffixEmbeds]
        toEval.append(contentsOf: audioEncoder.materializedArrays)
        toEval.append(contentsOf: embedTokens.arrays)
        for layer in layers { toEval.append(contentsOf: layer.arrays) }
        if let lmHead { toEval.append(contentsOf: lmHead.arrays) }
        eval(toEval)

        // Build shape-cached compiled L=1 decode segments (entry, N-1 bridges, exit).
        // Cached per batch size B (B=1 traced during warmup; larger B cached on first multi-chunk decode).
        // Using shape-specialized compile enables MLX.split over fused QKV and Gate+Up projections.
        let embRef = self.embedTokens
        let layer0 = builtLayers[0]
        let rmsEps = tc.rmsNormEps
        self.compiledEntry = MLX.compile { args in
            // args: [tokenIds [B, 1], posOffset [B] int32]
            let residual = embRef.embed(args[0])
            let posOffset = args[1]
            let normed = MLXFast.rmsNorm(residual, weight: layer0.inputNormW, eps: rmsEps)
            let qkvParts = MLX.split(layer0.qkvProj(normed), indices: [layer0.qDim, layer0.qDim + layer0.kvDim], axis: -1)
            var q = MLX.unflatten(qkvParts[0], axis: -1, shape: [layer0.numHeads, layer0.headDim])
            var k = MLX.unflatten(qkvParts[1], axis: -1, shape: [layer0.numKvHeads, layer0.headDim])
            let v = MLX.unflatten(qkvParts[2], axis: -1, shape: [layer0.numKvHeads, layer0.headDim]).transposed(0, 2, 1, 3)
            q = MLXFast.rmsNorm(q, weight: layer0.qNormW, eps: rmsEps).transposed(0, 2, 1, 3)
            k = MLXFast.rmsNorm(k, weight: layer0.kNormW, eps: rmsEps).transposed(0, 2, 1, 3)
            q = MLXFast.RoPE(q, dimensions: layer0.headDim, traditional: false, base: layer0.ropeTheta, scale: 1.0, offset: posOffset)
            k = MLXFast.RoPE(k, dimensions: layer0.headDim, traditional: false, base: layer0.ropeTheta, scale: 1.0, offset: posOffset)
            return [residual, q, k, v]
        }

        var bridges: [@Sendable ([MLXArray]) -> [MLXArray]] = []
        bridges.reserveCapacity(max(0, builtLayers.count - 1))
        for i in 0..<(builtLayers.count - 1) {
            let cur = builtLayers[i]
            let nxt = builtLayers[i + 1]
            bridges.append(MLX.compile { args in
                // args: [residual [B, 1, D], attnOut [B, H, 1, Dh], posOffset [B] int32]
                let residual = args[0]
                let attn = args[1].transposed(0, 2, 1, 3).flattened(start: 2, end: 3)
                let posOffset = args[2]
                let h = residual + cur.oProj(attn)
                let postNormed = MLXFast.rmsNorm(h, weight: cur.postNormW, eps: rmsEps)
                let gateUp = MLX.split(cur.gateUpProj(postNormed), parts: 2, axis: -1)
                let act = silu(gateUp[0]) * gateUp[1]
                let nextRes = h + cur.downProj(act)
                let nextNormed = MLXFast.rmsNorm(nextRes, weight: nxt.inputNormW, eps: rmsEps)
                let qkvParts = MLX.split(nxt.qkvProj(nextNormed), indices: [nxt.qDim, nxt.qDim + nxt.kvDim], axis: -1)
                var q = MLX.unflatten(qkvParts[0], axis: -1, shape: [nxt.numHeads, nxt.headDim])
                var k = MLX.unflatten(qkvParts[1], axis: -1, shape: [nxt.numKvHeads, nxt.headDim])
                let v = MLX.unflatten(qkvParts[2], axis: -1, shape: [nxt.numKvHeads, nxt.headDim]).transposed(0, 2, 1, 3)
                q = MLXFast.rmsNorm(q, weight: nxt.qNormW, eps: rmsEps).transposed(0, 2, 1, 3)
                k = MLXFast.rmsNorm(k, weight: nxt.kNormW, eps: rmsEps).transposed(0, 2, 1, 3)
                q = MLXFast.RoPE(q, dimensions: nxt.headDim, traditional: false, base: nxt.ropeTheta, scale: 1.0, offset: posOffset)
                k = MLXFast.RoPE(k, dimensions: nxt.headDim, traditional: false, base: nxt.ropeTheta, scale: 1.0, offset: posOffset)
                return [nextRes, q, k, v]
            })
        }
        self.compiledBridges = bridges

        let lastLayer = builtLayers[builtLayers.count - 1]
        let finalW = SendableMLXArray(value: self.finalNormW)
        let lmHeadRef = self.lmHead
        self.compiledExit = MLX.compile { args in
            // args: [residual [B, 1, D], attnOut [B, H, 1, Dh]]
            let residual = args[0]
            let attn = args[1].transposed(0, 2, 1, 3).flattened(start: 2, end: 3)
            let h = residual + lastLayer.oProj(attn)
            let postNormed = MLXFast.rmsNorm(h, weight: lastLayer.postNormW, eps: rmsEps)
            let gateUp = MLX.split(lastLayer.gateUpProj(postNormed), parts: 2, axis: -1)
            let act = silu(gateUp[0]) * gateUp[1]
            let finalRes = h + lastLayer.downProj(act)
            let finalNormed = MLXFast.rmsNorm(finalRes, weight: finalW.value, eps: rmsEps)
            let logits = lmHeadRef != nil ? lmHeadRef!(finalNormed) : embRef.asLinear(finalNormed)
            return [logits.argMax(axis: -1)]
        }
    }

    /// Minimal warmup that compiles all encoder, prefill, and B=1 decode Metal shaders.
    func warmup() async {
        _ = await wiredTicket.start()
        let tinyAudio = MLXArray.zeros([3200], dtype: .float32)
        _ = try? await transcribeSingleChunk(audio: tinyAudio, language: nil, maxTokens: 2)
    }

    func releaseMemory() async {
        _ = await wiredTicket.end()
    }

    // MARK: - Public Transcription API

    func transcribe(url: URL, language: String?) async throws -> String {
        let audio = try fastLoadAudioArray(from: url, targetSampleRate: 16000)
        return try await transcribe(audio: audio, language: language)
    }

    func transcribe(audio: MLXArray, language: String?, chunkDuration: Float = 20.0) async throws -> String {
        let forcedLanguage = normalizeLanguageName(language)
        let chunks = splitAudioBalanced(
            audio,
            sampleRate: 16000,
            maxChunkDuration: chunkDuration,
            minChunkDuration: 1.0
        )

        if chunks.count == 1 {
            let text = try await transcribeSingleChunk(
                audio: chunks[0],
                language: forcedLanguage,
                maxTokens: 8192
            )
            return text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }

        // Batch all chunks concurrently through the decoder!
        // Balanced splitting equalizes chunk durations, minimizing max(decodeSteps) across the batch.
        let texts = try await transcribeBatchedChunks(
            chunks: chunks,
            language: forcedLanguage,
            maxTokens: 8192
        )
        return texts.joined(separator: " ")
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }

    // MARK: - Core Inference

    @inline(__always)
    private func projectLogits(_ lastHidden: MLXArray) -> MLXArray {
        if let lmHead {
            return lmHead(lastHidden)
        }
        return embedTokens.asLinear(lastHidden)
    }

    private func runDecoderHiddenStates(
        _ inputsEmbeds: MLXArray,
        caches: [FastKVCache],
        maskOverride: MLXFast.ScaledDotProductAttentionMaskMode? = nil,
        ropeOffset: MLXArray? = nil
    ) -> MLXArray {
        let L = inputsEmbeds.dim(1)
        let mask: MLXFast.ScaledDotProductAttentionMaskMode = maskOverride ?? (L == 1 ? .none : .causal)
        var residual = inputsEmbeds
        var normed = MLXFast.rmsNorm(residual, weight: layers[0].inputNormW, eps: config.textConfig.rmsNormEps)

        let lastIndex = layers.count - 1
        for i in 0..<layers.count {
            let nextNormW = (i < lastIndex) ? layers[i + 1].inputNormW : finalNormW
            let out = layers[i].forward(
                residual: residual,
                normed: normed,
                mask: mask,
                cache: caches[i],
                ropeOffset: ropeOffset,
                nextNormW: nextNormW
            )
            residual = out.residual
            normed = out.nextNormed
        }
        return normed
    }

    private func decodeStepCompiled(
        _ tokenArr: MLXArray,
        posArr: MLXArray,
        mask: MLXFast.ScaledDotProductAttentionMaskMode,
        caches: [FastKVCache]
    ) -> MLXArray {
        var seg = compiledEntry([tokenArr, posArr])
        var residual = seg[0]
        var q = seg[1]
        var k = seg[2]
        var v = seg[3]

        let lastIdx = layers.count - 1
        let scale = layers[0].scale
        for i in 0..<lastIdx {
            let (kFull, vFull) = caches[i].update(keys: k, values: v)
            let attn = MLXFast.scaledDotProductAttention(
                queries: q, keys: kFull, values: vFull, scale: scale, mask: mask
            )
            seg = compiledBridges[i]([residual, attn, posArr])
            residual = seg[0]
            q = seg[1]
            k = seg[2]
            v = seg[3]
        }

        let (kFull, vFull) = caches[lastIdx].update(keys: k, values: v)
        let attn = MLXFast.scaledDotProductAttention(
            queries: q, keys: kFull, values: vFull, scale: scale, mask: mask
        )
        return compiledExit([residual, attn])[0]
    }

    private func decodeOneToken(_ tokenArr: MLXArray, caches: [FastKVCache]) -> MLXArray {
        // Use rank-1 [1] offset so B=1 and batched B>1 share the same compiled graph signature.
        let posArr = MLXArray([Int32(caches[0].offset)])
        return decodeStepCompiled(tokenArr, posArr: posArr, mask: .none, caches: caches)
    }

    private func runDecoderPrefillDirect(_ inputsEmbeds: MLXArray) -> (lastHidden: MLXArray, keys: [MLXArray], values: [MLXArray]) {
        var residual = inputsEmbeds
        var normed = MLXFast.rmsNorm(residual, weight: layers[0].inputNormW, eps: config.textConfig.rmsNormEps)
        var keys: [MLXArray] = []
        var values: [MLXArray] = []
        keys.reserveCapacity(layers.count)
        values.reserveCapacity(layers.count)
        let lastIndex = layers.count - 1
        for i in 0..<layers.count {
            let nextNormW = (i < lastIndex) ? layers[i + 1].inputNormW : finalNormW
            let out = layers[i].forwardPrefill(residual: residual, normed: normed, nextNormW: nextNormW)
            residual = out.residual
            normed = out.nextNormed
            keys.append(out.k)
            values.append(out.v)
        }
        let pLen = inputsEmbeds.dim(1)
        return (normed[0..., (pLen - 1)..<pLen, 0...], keys, values)
    }

    private func suffixEmbeds(for language: String?) async throws -> MLXArray {
        guard let language else { return defaultSuffixEmbeds }
        let suffixBase: [Int32] = [Int32(config.audioEndTokenId), 151645, 198, 151644, 77091, 198]
        if let langTok = tokenizer.tokenId(for: "language"),
           let nameTok = tokenizer.tokenId(for: "Ġ\(language)") {
            let ids = suffixBase + [Int32(langTok), Int32(nameTok), 151704]
            return embedTokens.embed(MLXArray(ids).expandedDimensions(axis: 0))
        }
        let encoded = try await tokenizer.encodeFallback("language \(language)<asr_text>")
        let ids = suffixBase + encoded.map(Int32.init)
        return embedTokens.embed(MLXArray(ids).expandedDimensions(axis: 0))
    }

    private func transcribeSingleChunk(
        audio: MLXArray,
        language: String?,
        maxTokens: Int
    ) async throws -> String {
        // 1. Pure-GPU Mel Spectrogram -> BF16 Audio Encoder
        let melSpec = melFrontend.qwenMelSpectrogram(audio)
        let audioFeatures = audioEncoder.encode(melFrames: melSpec)

        // 2. Direct prompt embedding splice (zero BPE tokenization of audio_pad, zero CPU sync!)
        let suffix = try await suffixEmbeds(for: language)
        let inputsEmbeds = MLX.concatenated(
            [defaultPrefixEmbeds, audioFeatures.expandedDimensions(axis: 0), suffix],
            axis: 1
        )
        let totalPromptTokens = inputsEmbeds.dim(1)

        // 3. Allocate contiguous KV caches (incremental 256-step growth avoids oversized copies)
        let tc = config.textConfig
        let caches = (0..<tc.numHiddenLayers).map { _ in
            FastKVCache(
                nKvHeads: tc.numKeyValueHeads,
                headDim: tc.headDim,
                initialCapacity: totalPromptTokens + 128,
                dtype: inputsEmbeds.dtype
            )
        }

        // 4. Single-pass prefill (chunked only if > 2048), projecting ONLY the final token through lm_head!
        let prefillStepSize = 2048
        var processed = 0
        var lastHidden: MLXArray!
        while processed < totalPromptTokens {
            let end = min(processed + prefillStepSize, totalPromptTokens)
            let chunkEmbeds = (processed == 0 && end == totalPromptTokens)
                ? inputsEmbeds
                : inputsEmbeds[0..., processed..<end, 0...]
            let hidden = runDecoderHiddenStates(chunkEmbeds, caches: caches)
            if end < totalPromptTokens {
                eval(hidden)
            } else {
                lastHidden = hidden[0..., (hidden.dim(1) - 1)..<hidden.dim(1), 0...]
            }
            processed = end
        }

        let firstLogits = projectLogits(lastHidden)
        var currentTokenArr = firstLogits[0..., 0, 0...].argMax(axis: -1).reshaped(1, 1)
        asyncEvalWithCaches(currentTokenArr, caches: caches)

        // 5. True double-buffered GPU/CPU pipelined autoregressive decode loop
        var generatedTokens: [Int] = []
        generatedTokens.reserveCapacity(128)

        for tokenIndex in 0..<maxTokens {
            var shouldStop = false
            var nextHolder: MLXArray?
            autoreleasepool {
                if tokenIndex + 1 < maxTokens {
                    let next = decodeOneToken(currentTokenArr, caches: caches)
                    asyncEvalWithCaches(next, caches: caches)
                    nextHolder = next
                }

                let tokenInt = currentTokenArr.item(Int.self)
                if eosTokens.contains(tokenInt) {
                    shouldStop = true
                    return
                }
                generatedTokens.append(tokenInt)

                if generatedTokens.count >= 24 {
                    let tail = generatedTokens.suffix(24)
                    if Set(tail).count <= 3 {
                        shouldStop = true
                        return
                    }
                }
            }
            if shouldStop { break }
            guard let next = nextHolder else { break }
            currentTokenArr = next
        }

        let decodedText = tokenizer.decode(tokens: generatedTokens)
        return parseGeneratedChunk(decodedText, forcedLanguage: language)
    }

    /// Batched multi-chunk transcription for >30s audio.
    /// Left-pads shorter chunks so every chunk runs in lockstep with exact per-chunk RoPE offsets and masks.
    private func transcribeBatchedChunks(
        chunks: [MLXArray],
        language: String?,
        maxTokens: Int
    ) async throws -> [String] {
        let B = chunks.count
        let suffix = try await suffixEmbeds(for: language)

        // 1. Batch-encode all chunks' mel spectrograms through the BF16 audio encoder in one pass
        let melSpecs = chunks.map { melFrontend.qwenMelSpectrogram($0) }
        let encodedAudioList = audioEncoder.encodeBatch(melSpecs)

        var chunkEmbedsList: [MLXArray] = []
        chunkEmbedsList.reserveCapacity(B)
        var promptLens: [Int] = []
        promptLens.reserveCapacity(B)

        for audioFeatures in encodedAudioList {
            let embeds = MLX.concatenated(
                [defaultPrefixEmbeds, audioFeatures.expandedDimensions(axis: 0), suffix],
                axis: 1
            )
            chunkEmbedsList.append(embeds)
            promptLens.append(embeds.dim(1))
        }

        let maxPromptLen = promptLens.max() ?? 0
        let padLens = promptLens.map { maxPromptLen - $0 }
        let dtype = defaultPrefixEmbeds.dtype
        let tc = config.textConfig

        // 2. Native-length `.causal` prefill per chunk (zero wasted left-pad prefill compute & zero
        // intermediate 512-slot KV allocations!), then assemble left-padded batched KV caches.
        var perChunkKeys: [[MLXArray]] = []
        var perChunkValues: [[MLXArray]] = []
        var lastHiddens: [MLXArray] = []
        perChunkKeys.reserveCapacity(B)
        perChunkValues.reserveCapacity(B)
        lastHiddens.reserveCapacity(B)

        for i in 0..<B {
            let prefill = runDecoderPrefillDirect(chunkEmbedsList[i])
            lastHiddens.append(prefill.lastHidden)
            perChunkKeys.append(prefill.keys)
            perChunkValues.append(prefill.values)
        }

        // Assemble left-padded batched KV caches [B, nKvHeads, cap, headDim]
        let batchedCap = max(256, ((maxPromptLen + 160 + 255) / 256) * 256)
        let caches: [FastKVCache] = (0..<tc.numHiddenLayers).map { layerIdx in
            let cache = FastKVCache(
                batchSize: B,
                nKvHeads: tc.numKeyValueHeads,
                headDim: tc.headDim,
                initialCapacity: batchedCap,
                dtype: dtype,
                growthBlock: 256
            )
            var kRows: [MLXArray] = []
            var vRows: [MLXArray] = []
            kRows.reserveCapacity(B)
            vRows.reserveCapacity(B)
            for b in 0..<B {
                let kValid = perChunkKeys[b][layerIdx]
                let vValid = perChunkValues[b][layerIdx]
                if padLens[b] > 0 {
                    let kPad = MLXArray.zeros([1, tc.numKeyValueHeads, padLens[b], tc.headDim], dtype: dtype)
                    let vPad = MLXArray.zeros([1, tc.numKeyValueHeads, padLens[b], tc.headDim], dtype: dtype)
                    kRows.append(MLX.concatenated([kPad, kValid], axis: 2))
                    vRows.append(MLX.concatenated([vPad, vValid], axis: 2))
                } else {
                    kRows.append(kValid)
                    vRows.append(vValid)
                }
            }
            cache.keys[0..., 0..., 0..<maxPromptLen, 0...] = MLX.concatenated(kRows, axis: 0)
            cache.values[0..., 0..., 0..<maxPromptLen, 0...] = MLX.concatenated(vRows, axis: 0)
            cache.offset = maxPromptLen
            return cache
        }
        perChunkKeys.removeAll(keepingCapacity: false)
        perChunkValues.removeAll(keepingCapacity: false)

        let lastHidden = MLX.concatenated(lastHiddens, axis: 0)  // [B, 1, hiddenDim]
        let firstLogits = projectLogits(lastHidden)  // [B, 1, vocab]
        var currentTokensArr = firstLogits[0..., 0, 0...].argMax(axis: -1).reshaped(B, 1)
        asyncEvalWithCaches(currentTokensArr, caches: caches)

        // Precompute reusable left-pad mask [B, 1, 1, maskCap] once (just slice per step!)
        var maskCap = batchedCap
        func buildPadMask(padLens currentPadLens: [Int], capacity: Int) -> MLXArray {
            let padArr = MLXArray(currentPadLens.map(Int32.init)).reshaped(currentPadLens.count, 1, 1, 1)
            let kPos = MLXArray(Int32(0)..<Int32(capacity)).reshaped(1, 1, 1, capacity)
            return MLX.where(kPos .>= padArr, MLXArray(Float(0.0)), MLXArray(Float(-1e9))).asType(dtype)
        }
        var activePadLens = padLens
        var fullPadMask = buildPadMask(padLens: activePadLens, capacity: maskCap)
        var activePromptLens = MLXArray(promptLens.map(Int32.init))

        // 5. Batched pipelined AR decode loop with dynamic active-batch compaction
        var allTokens = [[Int]](repeating: [], count: B)
        var activeOrigIdx = Array(0..<B)

        for step in 0..<maxTokens {
            let currentB = activeOrigIdx.count
            var nextHolder: MLXArray?
            var keepSlots: [Int] = []
            keepSlots.reserveCapacity(currentB)

            autoreleasepool {
                if step + 1 < maxTokens {
                    let kvLen = caches[0].offset + 1
                    if kvLen > maskCap {
                        maskCap = ((kvLen + 255) / 256) * 256
                        fullPadMask = buildPadMask(padLens: activePadLens, capacity: maskCap)
                    }
                    let decMaskMode: MLXFast.ScaledDotProductAttentionMaskMode =
                        (currentB == 1 && activePadLens[0] == 0)
                            ? .none
                            : .array(fullPadMask[0..., 0..., 0..., 0..<kvLen])
                    let decRopeOffset = activePromptLens + Int32(step)
                    let next = decodeStepCompiled(
                        currentTokensArr,
                        posArr: decRopeOffset,
                        mask: decMaskMode,
                        caches: caches
                    )
                    asyncEvalWithCaches(next, caches: caches)
                    nextHolder = next
                }

                let toks = currentTokensArr.flattened().asArray(Int32.self)
                for slot in 0..<currentB {
                    let origIdx = activeOrigIdx[slot]
                    let t = Int(toks[slot])
                    if eosTokens.contains(t) {
                        continue
                    }
                    allTokens[origIdx].append(t)
                    if allTokens[origIdx].count >= 24 {
                        let tail = allTokens[origIdx].suffix(24)
                        if Set(tail).count <= 3 {
                            continue
                        }
                    }
                    keepSlots.append(slot)
                }
            }
            if keepSlots.isEmpty { break }
            guard var next = nextHolder else { break }

            // Compact the active batch whenever any chunk finishes so remaining steps run at smaller B
            // (shape-cached per active batch size B).
            if keepSlots.count < currentB {
                let keepIdx = MLXArray(keepSlots.map(Int32.init))
                next = next[keepIdx]
                for cache in caches {
                    cache.keys = cache.keys[keepIdx]
                    cache.values = cache.values[keepIdx]
                }
                fullPadMask = fullPadMask[keepIdx]
                activePromptLens = activePromptLens[keepIdx]
                activePadLens = keepSlots.map { activePadLens[$0] }
                activeOrigIdx = keepSlots.map { activeOrigIdx[$0] }
            }
            currentTokensArr = next
        }

        return allTokens.map { toks in
            parseGeneratedChunk(tokenizer.decode(tokens: toks), forcedLanguage: language)
        }
    }

    // MARK: - Language Parsing (exact match with Qwen3ASRModel)

    private func normalizeLanguageName(_ language: String?) -> String? {
        guard let raw = language?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        let supported = Dictionary(uniqueKeysWithValues: config.supportLanguages.map { ($0.lowercased(), $0) })
        let lower = raw.lowercased()
        if let name = supported[lower] { return name }
        if let alias = Self.languageAliases[lower] {
            if supported.isEmpty { return alias }
            if let name = supported[alias.lowercased()] { return name }
        }
        return raw
    }

    private func parseGeneratedChunk(_ decodedText: String, forcedLanguage: String?) -> String {
        let trimmed = decodedText.trimmingCharacters(in: .whitespacesAndNewlines)
        if forcedLanguage != nil {
            return trimmed
        }
        let prefix = "language "
        let marker = "<asr_text>"
        if trimmed.hasPrefix(prefix), let range = trimmed.range(of: marker) {
            return trimmed[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return trimmed
    }
}
