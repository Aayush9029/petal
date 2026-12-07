import Foundation
import MLX
import MLXAudioSTT
import MLXNN

// MARK: - Fast Byte-Scanning Tekken Tokenizer

/// Scans `tekken.json` directly on raw UTF-8 bytes in ~3-5 ms (vs ~500 ms for `JSONDecoder`)
/// and base64-decodes only the tokens actually emitted during transcription.
final class FastTekkenTokenizer {
    private let fileData: Data
    private let vocabRanges: [(offset: Int, length: Int)]
    let nSpecial: Int
    private let specialIds: Set<Int>
    private var bytesCache: [Int: [UInt8]] = [:]

    init(modelDir: URL) throws {
        let tekkenURL = modelDir.appendingPathComponent("tekken.json")
        guard FileManager.default.fileExists(atPath: tekkenURL.path) else {
            throw FastMLXError.tokenizerLoadFailed("tekken.json not found at \(modelDir.path)")
        }
        let data = try Data(contentsOf: tekkenURL)
        self.fileData = data

        var parsedNSpecial = 1000
        var ranges: [(Int, Int)] = []
        ranges.reserveCapacity(150_000)
        var specials = Set<Int>()

        data.withUnsafeBytes { rawBuf in
            guard let ptr = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return }
            let count = rawBuf.count

            func findBytes(_ needle: [UInt8], from start: Int) -> Int? {
                let nLen = needle.count
                guard nLen > 0, start + nLen <= count else { return nil }
                let first = needle[0]
                var i = start
                let limit = count - nLen
                while i <= limit {
                    if ptr[i] == first {
                        var match = true
                        for j in 1..<nLen {
                            if ptr[i + j] != needle[j] {
                                match = false
                                break
                            }
                        }
                        if match { return i }
                    }
                    i += 1
                }
                return nil
            }

            func parseInt(from start: Int) -> (value: Int, end: Int)? {
                var i = start
                while i < count && (ptr[i] == 0x20 || ptr[i] == 0x09 || ptr[i] == 0x0A || ptr[i] == 0x0D || ptr[i] == 0x3A) {
                    i += 1
                }
                var val = 0
                var hasDigit = false
                while i < count && ptr[i] >= 0x30 && ptr[i] <= 0x39 {
                    val = val * 10 + Int(ptr[i] - 0x30)
                    hasDigit = true
                    i += 1
                }
                return hasDigit ? (val, i) : nil
            }

            // 1. Parse default_num_special_tokens from the header
            let specialKey = Array("\"default_num_special_tokens\"".utf8)
            if let pos = findBytes(specialKey, from: 0),
               let parsed = parseInt(from: pos + specialKey.count) {
                parsedNSpecial = parsed.value
            }

            // 2. Locate "vocab" array and scan every "token_bytes" base64 value until "special_tokens"
            let vocabKey = Array("\"vocab\"".utf8)
            let specialTokensKey = Array("\"special_tokens\"".utf8)
            let tokenBytesKey = Array("\"token_bytes\"".utf8)
            let rankKey = Array("\"rank\"".utf8)

            let vocabStart = findBytes(vocabKey, from: 0) ?? 0
            let specialStart = findBytes(specialTokensKey, from: vocabStart) ?? count

            var cursor = vocabStart
            let tbLen = tokenBytesKey.count
            while cursor < specialStart {
                guard let keyPos = findBytes(tokenBytesKey, from: cursor), keyPos < specialStart else {
                    break
                }
                var i = keyPos + tbLen
                // Skip whitespace and colon until opening quote
                while i < specialStart && ptr[i] != 0x22 { i += 1 }
                guard i < specialStart else { break }
                let strStart = i + 1
                i = strStart
                while i < specialStart && ptr[i] != 0x22 { i += 1 }
                guard i < specialStart else { break }
                ranges.append((strStart, i - strStart))
                cursor = i + 1
            }

            // 3. Parse special_tokens ranks (only ~1000 entries at the end of file)
            if specialStart < count {
                let audioKey = Array("\"audio\"".utf8)
                let specialEnd = findBytes(audioKey, from: specialStart) ?? count
                var sCursor = specialStart
                while sCursor < specialEnd {
                    guard let rPos = findBytes(rankKey, from: sCursor), rPos < specialEnd else {
                        break
                    }
                    if let parsed = parseInt(from: rPos + rankKey.count) {
                        specials.insert(parsed.value)
                        sCursor = parsed.end
                    } else {
                        sCursor = rPos + rankKey.count
                    }
                }
            }
        }

        self.nSpecial = parsedNSpecial
        self.vocabRanges = ranges
        self.specialIds = specials
    }

    func decode(tokenIds: [Int]) -> String {
        var out: [UInt8] = []
        out.reserveCapacity(tokenIds.count * 3)
        for tokenId in tokenIds {
            guard tokenId >= nSpecial, !specialIds.contains(tokenId) else { continue }
            if let cached = bytesCache[tokenId] {
                out.append(contentsOf: cached)
                continue
            }
            let vocabIdx = tokenId - nSpecial
            guard vocabIdx >= 0 && vocabIdx < vocabRanges.count else { continue }
            let range = vocabRanges[vocabIdx]
            let sub = fileData.subdata(in: range.offset..<(range.offset + range.length))
            let decoded = Data(base64Encoded: sub) ?? Data()
            let bytes = [UInt8](decoded)
            bytesCache[tokenId] = bytes
            out.append(contentsOf: bytes)
        }
        return String(decoding: out, as: UTF8.self)
    }
}

// MARK: - Voxtral Audio Encoder (Fused QKV + Fused W1/W3 + MLXFast.RoPE + Fused Add+RMSNorm)

private struct FastVoxtralEncoderLayer {
    let attnNormW: MLXArray
    let qkvProj: FastLinear
    let wo: FastLinear
    let ffnNormW: MLXArray
    let w13Proj: FastLinear
    let w2: FastLinear

    let nHeads: Int
    let headDim: Int
    let attnDim: Int
    let scale: Float
    let ropeTheta: Float
    let eps: Float

    var arrays: [MLXArray] {
        var all = [attnNormW, ffnNormW]
        all.append(contentsOf: qkvProj.arrays)
        all.append(contentsOf: wo.arrays)
        all.append(contentsOf: w13Proj.arrays)
        all.append(contentsOf: w2.arrays)
        return all
    }

    @inline(__always)
    func forwardFull(
        residual: MLXArray,
        normed: MLXArray,
        mask: MLXFast.ScaledDotProductAttentionMaskMode,
        nextNormW: MLXArray
    ) -> (residual: MLXArray, nextNormed: MLXArray) {
        let L = normed.dim(0)
        let qkv = qkvProj(normed)
        var q = qkv[0..., 0..<attnDim].reshaped(1, L, nHeads, headDim).transposed(0, 2, 1, 3)
        var k = qkv[0..., attnDim..<(2 * attnDim)].reshaped(1, L, nHeads, headDim).transposed(0, 2, 1, 3)
        let v = qkv[0..., (2 * attnDim)..<(3 * attnDim)].reshaped(1, L, nHeads, headDim).transposed(0, 2, 1, 3)

        q = MLXFast.RoPE(q, dimensions: headDim, traditional: true, base: ropeTheta, scale: 1.0, offset: 0)
        k = MLXFast.RoPE(k, dimensions: headDim, traditional: true, base: ropeTheta, scale: 1.0, offset: 0)

        let attn = MLXFast.scaledDotProductAttention(
            queries: q, keys: k, values: v, scale: scale, mask: mask
        ).transposed(0, 2, 1, 3).reshaped(L, attnDim)

        let attnOut = wo(attn)
        let mid = compiledAddRMSNorm1e5([residual, attnOut, ffnNormW])
        let ffnOut = w2(compiledSwiGLUSplit(w13Proj(mid[1])))
        let end = compiledAddRMSNorm1e5([mid[0], ffnOut, nextNormW])
        return (end[0], end[1])
    }

    @inline(__always)
    func forwardBatched(
        residual: MLXArray,
        normed: MLXArray,
        ropeOffset: MLXArray,
        nextNormW: MLXArray,
        saveTailCount: Int
    ) -> (residual: MLXArray, nextNormed: MLXArray, tailK: MLXArray?, tailV: MLXArray?) {
        let B = normed.dim(0)
        let L = normed.dim(1)
        let qkv = qkvProj(normed)
        var q = qkv[0..., 0..., 0..<attnDim].reshaped(B, L, nHeads, headDim).transposed(0, 2, 1, 3)
        var k = qkv[0..., 0..., attnDim..<(2 * attnDim)].reshaped(B, L, nHeads, headDim).transposed(0, 2, 1, 3)
        let v = qkv[0..., 0..., (2 * attnDim)..<(3 * attnDim)].reshaped(B, L, nHeads, headDim).transposed(0, 2, 1, 3)

        q = MLXFast.RoPE(q, dimensions: headDim, traditional: true, base: ropeTheta, scale: 1.0, offset: ropeOffset)
        k = MLXFast.RoPE(k, dimensions: headDim, traditional: true, base: ropeTheta, scale: 1.0, offset: ropeOffset)

        let tailK: MLXArray?
        let tailV: MLXArray?
        if saveTailCount > 0 {
            let start = L - saveTailCount
            tailK = k[(B - 1)..<B, 0..., start..<L, 0...]
            tailV = v[(B - 1)..<B, 0..., start..<L, 0...]
        } else {
            tailK = nil
            tailV = nil
        }

        let attn = MLXFast.scaledDotProductAttention(
            queries: q, keys: k, values: v, scale: scale, mask: .causal
        ).transposed(0, 2, 1, 3).reshaped(B, L, attnDim)

        let attnOut = wo(attn)
        let mid = compiledAddRMSNorm1e5([residual, attnOut, ffnNormW])
        let ffnOut = w2(compiledSwiGLUSplit(w13Proj(mid[1])))
        let end = compiledAddRMSNorm1e5([mid[0], ffnOut, nextNormW])
        return (end[0], end[1], tailK, tailV)
    }

    @inline(__always)
    func forwardTail(
        residual: MLXArray,
        normed: MLXArray,
        startPos: Int,
        prevK: MLXArray,
        prevV: MLXArray,
        nextNormW: MLXArray
    ) -> (residual: MLXArray, nextNormed: MLXArray) {
        let L = normed.dim(0)
        let qkv = qkvProj(normed)
        var q = qkv[0..., 0..<attnDim].reshaped(1, L, nHeads, headDim).transposed(0, 2, 1, 3)
        var k = qkv[0..., attnDim..<(2 * attnDim)].reshaped(1, L, nHeads, headDim).transposed(0, 2, 1, 3)
        let v = qkv[0..., (2 * attnDim)..<(3 * attnDim)].reshaped(1, L, nHeads, headDim).transposed(0, 2, 1, 3)

        q = MLXFast.RoPE(q, dimensions: headDim, traditional: true, base: ropeTheta, scale: 1.0, offset: startPos)
        k = MLXFast.RoPE(k, dimensions: headDim, traditional: true, base: ropeTheta, scale: 1.0, offset: startPos)

        let kFull = MLX.concatenated([prevK, k], axis: 2)
        let vFull = MLX.concatenated([prevV, v], axis: 2)
        // Since kFull has exact length slidingWindow (prevLen + L = sw), every query in [chunkStart..<seqLen]
        // sees all keys <= qPos within the window, which is exact bottom-right aligned `.causal` FlashAttention!
        let attn = MLXFast.scaledDotProductAttention(
            queries: q, keys: kFull, values: vFull, scale: scale, mask: .causal
        ).transposed(0, 2, 1, 3).reshaped(L, attnDim)

        let attnOut = wo(attn)
        let mid = compiledAddRMSNorm1e5([residual, attnOut, ffnNormW])
        let ffnOut = w2(compiledSwiGLUSplit(w13Proj(mid[1])))
        let end = compiledAddRMSNorm1e5([mid[0], ffnOut, nextNormW])
        return (end[0], end[1])
    }
}

private final class FastVoxtralEncoder {
    let config: VoxtralRealtimeEncoderConfig
    let dtype: DType
    let conv0W: MLXArray, conv0B: MLXArray
    let conv1W: MLXArray, conv1B: MLXArray
    let layers: [FastVoxtralEncoderLayer]
    let normW: MLXArray
    let proj0: FastLinear
    let proj2: FastLinear

    init(
        config: VoxtralRealtimeEncoderConfig,
        weights: [String: MLXArray],
        groupSize: Int,
        bits: Int,
        mode: QuantizationMode
    ) throws {
        self.config = config
        func req(_ key: String) throws -> MLXArray {
            guard let w = weights[key] else { throw FastMLXError.missingWeight(key) }
            return w
        }
        self.conv0W = try req("encoder.conv_layers_0_conv.conv.weight")
        self.conv0B = try req("encoder.conv_layers_0_conv.conv.bias")
        self.conv1W = try req("encoder.conv_layers_1_conv.conv.weight")
        self.conv1B = try req("encoder.conv_layers_1_conv.conv.bias")
        self.dtype = conv0W.dtype

        let attnDim = config.nHeads * config.headDim
        let scale = pow(Float(config.headDim), -0.5)
        var built: [FastVoxtralEncoderLayer] = []
        built.reserveCapacity(config.nLayers)
        for i in 0..<config.nLayers {
            let p = "encoder.transformer_layers.\(i)"
            let wq = try FastLinear.load(prefix: "\(p).attention.wq", from: weights, groupSize: groupSize, bits: bits, mode: mode)
            let wk = try FastLinear.load(prefix: "\(p).attention.wk", from: weights, groupSize: groupSize, bits: bits, mode: mode)
            let wv = try FastLinear.load(prefix: "\(p).attention.wv", from: weights, groupSize: groupSize, bits: bits, mode: mode)
            let qkv = try FastLinear.fuse([wq, wk, wv])
            let wo = try FastLinear.load(prefix: "\(p).attention.wo", from: weights, groupSize: groupSize, bits: bits, mode: mode)

            let w1 = try FastLinear.load(prefix: "\(p).feed_forward_w1", from: weights, groupSize: groupSize, bits: bits, mode: mode)
            let w3 = try FastLinear.load(prefix: "\(p).feed_forward_w3", from: weights, groupSize: groupSize, bits: bits, mode: mode)
            let w13 = try FastLinear.fuse([w1, w3])
            let w2 = try FastLinear.load(prefix: "\(p).feed_forward_w2", from: weights, groupSize: groupSize, bits: bits, mode: mode)

            built.append(FastVoxtralEncoderLayer(
                attnNormW: try req("\(p).attention_norm.weight"),
                qkvProj: qkv,
                wo: wo,
                ffnNormW: try req("\(p).ffn_norm.weight"),
                w13Proj: w13,
                w2: w2,
                nHeads: config.nHeads,
                headDim: config.headDim,
                attnDim: attnDim,
                scale: scale,
                ropeTheta: config.ropeTheta,
                eps: config.normEps
            ))
        }
        self.layers = built
        self.normW = try req("encoder.transformer_norm.weight")
        self.proj0 = try FastLinear.load(prefix: "encoder.audio_language_projection_0", from: weights, groupSize: groupSize, bits: bits, mode: mode)
        self.proj2 = try FastLinear.load(prefix: "encoder.audio_language_projection_2", from: weights, groupSize: groupSize, bits: bits, mode: mode)
    }

    var materializedArrays: [MLXArray] {
        var all: [MLXArray] = [conv0W, conv0B, conv1W, conv1B, normW]
        for l in layers { all.append(contentsOf: l.arrays) }
        all.append(contentsOf: proj0.arrays)
        all.append(contentsOf: proj2.arrays)
        return all
    }

    /// Run the conv stem on mel `[nMels, nFrames]` -> `[convLen, dim]`.
    func convStem(_ mel: MLXArray) -> MLXArray {
        var x = mel.asType(dtype).transposed(1, 0).expandedDimensions(axis: 0)
        x = MLX.padded(x, widths: [IntOrPair(0), IntOrPair((2, 0)), IntOrPair(0)])
        x = compiledGelu(MLX.conv1d(x, conv0W, stride: 1, padding: 0) + conv0B)
        x = MLX.padded(x, widths: [IntOrPair(0), IntOrPair((1, 0)), IntOrPair(0)])
        x = compiledGelu(MLX.conv1d(x, conv1W, stride: 2, padding: 0) + conv1B)
        x = x.squeezed(axis: 0)

        let trunc = x.dim(0) % config.downsampleFactor
        if trunc > 0 {
            x = x[trunc...]
        }
        return x
    }

    /// Encode multiple balanced chunks in micro-batches (<= 4 chunks at a time) so GPU stays
    /// saturated while keeping encoder activation/KV memory bounded in cache.
    func encodeBatch(_ mels: [MLXArray]) -> [(adapterOut: MLXArray, nAudioTotal: Int)] {
        let convOuts = mels.map { convStem($0) }
        let maxEncBatch = 4
        if convOuts.count <= maxEncBatch {
            return encodeConvBatch(convOuts)
        }
        var results: [(adapterOut: MLXArray, nAudioTotal: Int)] = []
        results.reserveCapacity(convOuts.count)
        var start = 0
        while start < convOuts.count {
            let end = min(start + maxEncBatch, convOuts.count)
            let batchOut = encodeConvBatch(Array(convOuts[start..<end]))
            eval(batchOut.map(\.adapterOut))
            results.append(contentsOf: batchOut)
            start = end
        }
        return results
    }

    private func encodeConvBatch(_ convOuts: [MLXArray]) -> [(adapterOut: MLXArray, nAudioTotal: Int)] {
        let maxConvLen = convOuts.map { $0.dim(0) }.max() ?? 0
        let ds = config.downsampleFactor
        let sw = config.slidingWindow
        let B = convOuts.count

        if B > 1 && maxConvLen > 0 && maxConvLen <= sw {
            var padded: [MLXArray] = []
            padded.reserveCapacity(B)
            for c in convOuts {
                let len = c.dim(0)
                if len < maxConvLen {
                    padded.append(MLX.concatenated([c, MLXArray.zeros([maxConvLen - len, config.dim], dtype: dtype)], axis: 0))
                } else {
                    padded.append(c)
                }
            }
            let batchedIn = MLX.stacked(padded, axis: 0)  // [B, maxConvLen, dim]
            let offsets = MLXArray([Int32](repeating: 0, count: B))
            var residual = batchedIn
            var normed = MLXFast.rmsNorm(residual, weight: layers[0].attnNormW, eps: config.normEps)
            let lastIdx = layers.count - 1
            for i in 0..<layers.count {
                let nextW = (i < lastIdx) ? layers[i + 1].attnNormW : normW
                let out = layers[i].forwardBatched(
                    residual: residual,
                    normed: normed,
                    ropeOffset: offsets,
                    nextNormW: nextW,
                    saveTailCount: 0
                )
                residual = out.residual
                normed = out.nextNormed
            }
            let maxDsLen = maxConvLen / ds
            var proj = normed[0..., 0..<(maxDsLen * ds), 0...].reshaped(B, maxDsLen, config.dim * ds)
            proj = proj2(compiledGelu(proj0(proj)))
            return convOuts.enumerated().map { idx, c in
                let nAudio = c.dim(0) / ds
                return (proj[idx, 0..<nAudio, 0...], nAudio)
            }
        }

        if B > 1 && maxConvLen > sw && maxConvLen <= sw * 2 {
            // 2 batched passes for all B chunks: Pass 1 = [B, sw, dim], Pass 2 = [B, maxTailLen, dim]
            let maxTailLen = maxConvLen - sw
            let saveTailCount = sw - maxTailLen
            var headList: [MLXArray] = []
            var tailList: [MLXArray] = []
            headList.reserveCapacity(B)
            tailList.reserveCapacity(B)

            for c in convOuts {
                let len = c.dim(0)
                if len >= sw {
                    headList.append(c[0..<sw, 0...])
                    let tLen = len - sw
                    if tLen == maxTailLen {
                        tailList.append(c[sw..<len, 0...])
                    } else if tLen > 0 {
                        tailList.append(MLX.concatenated([c[sw..<len, 0...], MLXArray.zeros([maxTailLen - tLen, config.dim], dtype: dtype)], axis: 0))
                    } else {
                        tailList.append(MLXArray.zeros([maxTailLen, config.dim], dtype: dtype))
                    }
                } else {
                    headList.append(MLX.concatenated([c, MLXArray.zeros([sw - len, config.dim], dtype: dtype)], axis: 0))
                    tailList.append(MLXArray.zeros([maxTailLen, config.dim], dtype: dtype))
                }
            }

            let headIn = MLX.stacked(headList, axis: 0)  // [B, sw, dim]
            let offsets0 = MLXArray([Int32](repeating: 0, count: B))
            var res0 = headIn
            var norm0 = MLXFast.rmsNorm(res0, weight: layers[0].attnNormW, eps: config.normEps)
            var savedK: [MLXArray] = []
            var savedV: [MLXArray] = []
            savedK.reserveCapacity(layers.count)
            savedV.reserveCapacity(layers.count)

            let lastIdx = layers.count - 1
            for i in 0..<layers.count {
                let layer = layers[i]
                let nextW = (i < lastIdx) ? layers[i + 1].attnNormW : normW
                let qkv = layer.qkvProj(norm0)
                var q = qkv[0..., 0..., 0..<layer.attnDim].reshaped(B, sw, layer.nHeads, layer.headDim).transposed(0, 2, 1, 3)
                var k = qkv[0..., 0..., layer.attnDim..<(2 * layer.attnDim)].reshaped(B, sw, layer.nHeads, layer.headDim).transposed(0, 2, 1, 3)
                let v = qkv[0..., 0..., (2 * layer.attnDim)..<(3 * layer.attnDim)].reshaped(B, sw, layer.nHeads, layer.headDim).transposed(0, 2, 1, 3)
                q = MLXFast.RoPE(q, dimensions: layer.headDim, traditional: true, base: layer.ropeTheta, scale: 1.0, offset: offsets0)
                k = MLXFast.RoPE(k, dimensions: layer.headDim, traditional: true, base: layer.ropeTheta, scale: 1.0, offset: offsets0)
                if saveTailCount > 0 {
                    savedK.append(k[0..., 0..., (sw - saveTailCount)..<sw, 0...])
                    savedV.append(v[0..., 0..., (sw - saveTailCount)..<sw, 0...])
                } else {
                    savedK.append(k[0..., 0..., 0..<0, 0...])
                    savedV.append(v[0..., 0..., 0..<0, 0...])
                }
                let attn = MLXFast.scaledDotProductAttention(queries: q, keys: k, values: v, scale: layer.scale, mask: .causal)
                    .transposed(0, 2, 1, 3).reshaped(B, sw, layer.attnDim)
                let mid = compiledAddRMSNorm1e5([res0, layer.wo(attn), layer.ffnNormW])
                let end = compiledAddRMSNorm1e5([mid[0], layer.w2(compiledSwiGLUSplit(layer.w13Proj(mid[1]))), nextW])
                res0 = end[0]
                norm0 = end[1]
            }

            // Pass 2: batched tail [B, maxTailLen, dim]
            let tailIn = MLX.stacked(tailList, axis: 0)
            let offsets1 = MLXArray([Int32](repeating: Int32(sw), count: B))
            var res1 = tailIn
            var norm1 = MLXFast.rmsNorm(res1, weight: layers[0].attnNormW, eps: config.normEps)
            for i in 0..<layers.count {
                let layer = layers[i]
                let nextW = (i < lastIdx) ? layers[i + 1].attnNormW : normW
                let qkv = layer.qkvProj(norm1)
                var q = qkv[0..., 0..., 0..<layer.attnDim].reshaped(B, maxTailLen, layer.nHeads, layer.headDim).transposed(0, 2, 1, 3)
                var k = qkv[0..., 0..., layer.attnDim..<(2 * layer.attnDim)].reshaped(B, maxTailLen, layer.nHeads, layer.headDim).transposed(0, 2, 1, 3)
                let v = qkv[0..., 0..., (2 * layer.attnDim)..<(3 * layer.attnDim)].reshaped(B, maxTailLen, layer.nHeads, layer.headDim).transposed(0, 2, 1, 3)
                q = MLXFast.RoPE(q, dimensions: layer.headDim, traditional: true, base: layer.ropeTheta, scale: 1.0, offset: offsets1)
                k = MLXFast.RoPE(k, dimensions: layer.headDim, traditional: true, base: layer.ropeTheta, scale: 1.0, offset: offsets1)
                let kFull = saveTailCount > 0 ? MLX.concatenated([savedK[i], k], axis: 2) : k
                let vFull = saveTailCount > 0 ? MLX.concatenated([savedV[i], v], axis: 2) : v
                let attn = MLXFast.scaledDotProductAttention(queries: q, keys: kFull, values: vFull, scale: layer.scale, mask: .causal)
                    .transposed(0, 2, 1, 3).reshaped(B, maxTailLen, layer.attnDim)
                let mid = compiledAddRMSNorm1e5([res1, layer.wo(attn), layer.ffnNormW])
                let end = compiledAddRMSNorm1e5([mid[0], layer.w2(compiledSwiGLUSplit(layer.w13Proj(mid[1]))), nextW])
                res1 = end[0]
                norm1 = end[1]
            }

            let merged = MLX.concatenated([norm0, norm1], axis: 1)  // [B, maxConvLen, dim]
            let maxDsLen = maxConvLen / ds
            var proj = merged[0..., 0..<(maxDsLen * ds), 0...].reshaped(B, maxDsLen, config.dim * ds)
            proj = proj2(compiledGelu(proj0(proj)))
            return convOuts.enumerated().map { idx, c in
                let nAudio = c.dim(0) / ds
                return (proj[idx, 0..<nAudio, 0...], nAudio)
            }
        }

        // Fallback for >2*slidingWindow chunks
        return convOuts.map { x in
            let seqLen = x.dim(0)
            let nAudioTotal = seqLen / ds
            let encoded = seqLen <= sw ? encodeFull(x) : encodeChunked(x)
            guard nAudioTotal > 0 else { return (encoded[0..<0, 0...], 0) }
            var projected = encoded[0..<(nAudioTotal * ds), 0...].reshaped(nAudioTotal, config.dim * ds)
            projected = proj2(compiledGelu(proj0(projected)))
            return (projected, nAudioTotal)
        }
    }

    /// Encode mel `[nMels, nFrames]` -> `(adapterOut [nAudioTotal, decoderDim], nAudioTotal)`.
    func encode(_ mel: MLXArray) -> (adapterOut: MLXArray, nAudioTotal: Int) {
        let x = convStem(mel)

        let seqLen = x.dim(0)
        let ds = config.downsampleFactor
        let nAudioTotal = seqLen / ds

        let encoded: MLXArray
        if seqLen <= config.slidingWindow {
            encoded = encodeFull(x)
        } else {
            encoded = encodeChunked(x)
        }

        guard nAudioTotal > 0 else {
            return (encoded[0..<0, 0...], 0)
        }
        var projected = encoded[0..<(nAudioTotal * ds), 0...].reshaped(nAudioTotal, config.dim * ds)
        projected = compiledGelu(proj0(projected))
        projected = proj2(projected)
        return (projected, nAudioTotal)
    }

    private func encodeFull(_ convOut: MLXArray) -> MLXArray {
        let mask: MLXFast.ScaledDotProductAttentionMaskMode = convOut.dim(0) == 1 ? .none : .causal
        var residual = convOut
        var normed = MLXFast.rmsNorm(residual, weight: layers[0].attnNormW, eps: config.normEps)
        let lastIdx = layers.count - 1
        for i in 0..<layers.count {
            let nextW = (i < lastIdx) ? layers[i + 1].attnNormW : normW
            let out = layers[i].forwardFull(residual: residual, normed: normed, mask: mask, nextNormW: nextW)
            residual = out.residual
            normed = out.nextNormed
        }
        return normed
    }

    private func encodeChunked(_ convOut: MLXArray) -> MLXArray {
        let seqLen = convOut.dim(0)
        let sw = config.slidingWindow
        let numFullChunks = seqLen / sw
        let tailLen = seqLen % sw
        let fullFrames = numFullChunks * sw
        let saveTailCount = tailLen > 0 ? (sw - tailLen) : 0

        // Batch ALL full sliding-window chunks [numFullChunks, sw, dim] in ONE forward pass!
        // Because each full chunk trims prior KV down to its own `sw` frames, all full chunks
        // are independent with exact per-chunk RoPE offsets `[0, sw, 2*sw, ...]` and `.causal` SDPA.
        let batchedIn = convOut[0..<fullFrames, 0...].reshaped(numFullChunks, sw, config.dim)
        let offsets = MLXArray((0..<numFullChunks).map { Int32($0 * sw) })

        var residual = batchedIn
        var normed = MLXFast.rmsNorm(residual, weight: layers[0].attnNormW, eps: config.normEps)
        var savedK: [MLXArray] = []
        var savedV: [MLXArray] = []
        if saveTailCount > 0 {
            savedK.reserveCapacity(layers.count)
            savedV.reserveCapacity(layers.count)
        }

        let lastIdx = layers.count - 1
        for i in 0..<layers.count {
            let nextW = (i < lastIdx) ? layers[i + 1].attnNormW : normW
            let out = layers[i].forwardBatched(
                residual: residual,
                normed: normed,
                ropeOffset: offsets,
                nextNormW: nextW,
                saveTailCount: saveTailCount
            )
            residual = out.residual
            normed = out.nextNormed
            if let tk = out.tailK, let tv = out.tailV {
                savedK.append(tk)
                savedV.append(tv)
            }
        }

        let fullEncoded = normed.reshaped(fullFrames, config.dim)
        guard tailLen > 0 else { return fullEncoded }

        // Encode trailing partial chunk attending over the last chunk's trailing `sw - tailLen` keys
        var tailRes = convOut[fullFrames..<seqLen, 0...]
        var tailNorm = MLXFast.rmsNorm(tailRes, weight: layers[0].attnNormW, eps: config.normEps)
        for i in 0..<layers.count {
            let nextW = (i < lastIdx) ? layers[i + 1].attnNormW : normW
            let out = layers[i].forwardTail(
                residual: tailRes,
                normed: tailNorm,
                startPos: fullFrames,
                prevK: savedK[i],
                prevV: savedV[i],
                nextNormW: nextW
            )
            tailRes = out.residual
            tailNorm = out.nextNormed
        }

        return MLX.concatenated([fullEncoded, tailNorm], axis: 0)
    }
}

// MARK: - Voxtral 26-Layer Decoder (Fused QKV + Fused W1/W3 + Folded AdaRMSNorm + MLXFast.RoPE)

private struct FastVoxtralDecoderLayer: @unchecked Sendable {
    let attnNormW: MLXArray
    let wq: FastLinear
    let wk: FastLinear
    let wv: FastLinear
    let wo: FastLinear
    /// Already has `(1.0 + adaScale)` folded into `ffn_norm.weight` for the fixed transcription delay!
    let foldedFFNNormW: MLXArray
    let w1: FastLinear
    let w3: FastLinear
    let w2: FastLinear

    let nHeads: Int
    let nKvHeads: Int
    let headDim: Int
    let qDim: Int
    let scale: Float
    let ropeTheta: Float

    var arrays: [MLXArray] {
        var all = [attnNormW, foldedFFNNormW]
        all.append(contentsOf: wq.arrays)
        all.append(contentsOf: wk.arrays)
        all.append(contentsOf: wv.arrays)
        all.append(contentsOf: wo.arrays)
        all.append(contentsOf: w1.arrays)
        all.append(contentsOf: w3.arrays)
        all.append(contentsOf: w2.arrays)
        return all
    }

    @inline(__always)
    func forwardBatched(
        residual: MLXArray,
        normed: MLXArray,
        startPos: Int,
        mask: MLXFast.ScaledDotProductAttentionMaskMode,
        cache: FastKVCache,
        nextNormW: MLXArray
    ) -> (residual: MLXArray, nextNormed: MLXArray) {
        var q = MLX.unflatten(wq(normed), axis: -1, shape: [nHeads, headDim]).transposed(0, 2, 1, 3)
        var k = MLX.unflatten(wk(normed), axis: -1, shape: [nKvHeads, headDim]).transposed(0, 2, 1, 3)
        let v = MLX.unflatten(wv(normed), axis: -1, shape: [nKvHeads, headDim]).transposed(0, 2, 1, 3)

        q = MLXFast.RoPE(q, dimensions: headDim, traditional: true, base: ropeTheta, scale: 1.0, offset: startPos)
        k = MLXFast.RoPE(k, dimensions: headDim, traditional: true, base: ropeTheta, scale: 1.0, offset: startPos)

        let (kFull, vFull) = cache.update(keys: k, values: v)
        let attn = MLXFast.scaledDotProductAttention(
            queries: q, keys: kFull, values: vFull, scale: scale, mask: mask
        ).transposed(0, 2, 1, 3).flattened(start: 2, end: 3)

        let attnOut = wo(attn)
        let mid = compiledAddRMSNorm1e5([residual, attnOut, foldedFFNNormW])
        let ffnOut = w2(compiledSwiGLU(w1(mid[1]), w3(mid[1])))
        let end = compiledAddRMSNorm1e5([mid[0], ffnOut, nextNormW])
        return (end[0], end[1])
    }

    @inline(__always)
    func forward(
        residual: MLXArray,
        normed: MLXArray,
        startPos: Int,
        mask: MLXFast.ScaledDotProductAttentionMaskMode,
        cache: FastKVCache,
        nextNormW: MLXArray
    ) -> (residual: MLXArray, nextNormed: MLXArray) {
        let L = normed.dim(0)
        var q = wq(normed).reshaped(1, L, nHeads, headDim).transposed(0, 2, 1, 3)
        var k = wk(normed).reshaped(1, L, nKvHeads, headDim).transposed(0, 2, 1, 3)
        let v = wv(normed).reshaped(1, L, nKvHeads, headDim).transposed(0, 2, 1, 3)

        q = MLXFast.RoPE(q, dimensions: headDim, traditional: true, base: ropeTheta, scale: 1.0, offset: startPos)
        k = MLXFast.RoPE(k, dimensions: headDim, traditional: true, base: ropeTheta, scale: 1.0, offset: startPos)

        let (kFull, vFull) = cache.update(keys: k, values: v)
        let attn = MLXFast.scaledDotProductAttention(
            queries: q, keys: kFull, values: vFull, scale: scale, mask: mask
        ).transposed(0, 2, 1, 3).reshaped(L, qDim)

        let attnOut = wo(attn)
        let mid = compiledAddRMSNorm1e5([residual, attnOut, foldedFFNNormW])
        let ffnOut = w2(compiledSwiGLU(w1(mid[1]), w3(mid[1])))
        let end = compiledAddRMSNorm1e5([mid[0], ffnOut, nextNormW])
        return (end[0], end[1])
    }
}

// MARK: - FastVoxtralRealtimeEngine

final class FastVoxtralRealtimeEngine: @unchecked Sendable {
    let config: VoxtralRealtimeConfig
    private let melFrontend: FastMelFrontend
    private let encoder: FastVoxtralEncoder
    private let tokEmbeddings: FastEmbedding
    private let decoderLayers: [FastVoxtralDecoderLayer]
    private let decoderNormW: MLXArray
    private let tokenizer: FastTekkenTokenizer
    private let promptTextEmbeds: MLXArray
    private let promptLength: Int
    private let nDelay: Int
    // Compiled static-shape L=1 decode segments
    private let compiledEntry: @Sendable ([MLXArray]) -> [MLXArray]
    private let compiledBridges: [@Sendable ([MLXArray]) -> [MLXArray]]
    private let compiledExit: @Sendable ([MLXArray]) -> [MLXArray]

    private let wiredTicket: WiredMemoryTicket
    private let chunkDurationSec: Float
    private let maxBatchSize: Int

    private static let sampleRate = 16000
    private static let rawAudioLengthPerToken = 1280
    private static let hopLength = 160
    private static let audioLengthPerToken = 8

    init(
        modelDir: URL,
        quantizeEmbeddingsBits: Int? = 4,
        chunkDurationSec: Float = 10.5,
        maxBatchSize: Int = 6
    ) throws {
        self.chunkDurationSec = chunkDurationSec
        self.maxBatchSize = maxBatchSize
        let configData = try Data(contentsOf: modelDir.appendingPathComponent("config.json"))
        let config = try JSONDecoder().decode(VoxtralRealtimeConfig.self, from: configData)
        self.config = config

        // Parse quantization config
        struct QuantRoot: Decodable {
            struct Q: Decodable {
                let group_size: Int?
                let bits: Int?
                let mode: String?
            }
            let quantization: Q?
            let quantization_config: Q?
        }
        let qRoot = try? JSONDecoder().decode(QuantRoot.self, from: configData)
        let qCfg = qRoot?.quantization ?? qRoot?.quantization_config
        let groupSize = qCfg?.group_size ?? 64
        let bits = qCfg?.bits ?? 4
        let mode: QuantizationMode = (qCfg?.mode == "mxfp4") ? .mxfp4 : .affine

        self.tokenizer = try FastTekkenTokenizer(modelDir: modelDir)
        let a = config.audioEncodingArgs
        self.melFrontend = FastMelFrontend(
            sampleRate: a.samplingRate, nFft: a.windowSize, hopLength: a.hopLength, nMels: a.numMelBins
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

        let weights = Self.sanitize(weights: rawWeights)
        let modelDType = weights["encoder.conv_layers_0_conv.conv.weight"]?.dtype ?? .float16

        self.encoder = try FastVoxtralEncoder(
            config: config.encoderArgs, weights: weights, groupSize: groupSize, bits: bits, mode: mode
        )

        let loadedEmb = try FastEmbedding.load(
            prefix: "decoder.tok_embeddings", from: weights, groupSize: groupSize, bits: bits, mode: mode
        )
        if let qBits = quantizeEmbeddingsBits {
            self.tokEmbeddings = loadedEmb.quantizedIfDense(groupSize: 64, bits: qBits, mode: .affine)
        } else {
            self.tokEmbeddings = loadedEmb
        }

        // Precompute fixed time conditioning embedding & fold (1 + adaScale) into ffn_norm.weight!
        let delayTokens = Self.numDelayTokens(config.transcriptionDelayMs)
        self.nDelay = delayTokens
        self.promptLength = 1 + config.nLeftPadTokens + delayTokens

        let tCond: MLXArray = {
            let halfDim = config.decoder.dim / 2
            let invFreq = MLX.exp(-log(Float(10000.0)) * MLXArray(0..<halfDim).asType(.float32) / Float(halfDim))
            let emb = Float(delayTokens) * invFreq
            return MLX.concatenated([MLX.cos(emb), MLX.sin(emb)], axis: 0)
        }()

        let dc = config.decoder
        let qDim = dc.nHeads * dc.headDim
        let scale = pow(Float(dc.headDim), -0.5)

        var builtDecoder: [FastVoxtralDecoderLayer] = []
        builtDecoder.reserveCapacity(dc.nLayers)
        for i in 0..<dc.nLayers {
            let p = "decoder.layers.\(i)"
            guard let attnNormW = weights["\(p).attention_norm.weight"],
                  let ffnNormW = weights["\(p).ffn_norm.weight"]
            else {
                throw FastMLXError.missingWeight("\(p) norm")
            }

            let foldedFFNNormW: MLXArray
            if dc.adaRmsNormTCond,
               let adaDownW = weights["\(p).ada_rms_norm_t_cond.ada_down.weight"],
               let adaUpW = weights["\(p).ada_rms_norm_t_cond.ada_up.weight"] {
                let hidden = gelu(MLX.matmul(tCond, adaDownW.asType(.float32).T))
                let adaScale = MLX.matmul(hidden, adaUpW.asType(.float32).T).asType(modelDType)
                foldedFFNNormW = (ffnNormW * (MLXArray(Float(1.0)).asType(modelDType) + adaScale)).asType(modelDType)
            } else {
                foldedFFNNormW = ffnNormW
            }

            let wq = try FastLinear.load(prefix: "\(p).attention.wq", from: weights, groupSize: groupSize, bits: bits, mode: mode)
            let wk = try FastLinear.load(prefix: "\(p).attention.wk", from: weights, groupSize: groupSize, bits: bits, mode: mode)
            let wv = try FastLinear.load(prefix: "\(p).attention.wv", from: weights, groupSize: groupSize, bits: bits, mode: mode)
            let wo = try FastLinear.load(prefix: "\(p).attention.wo", from: weights, groupSize: groupSize, bits: bits, mode: mode)

            let w1 = try FastLinear.load(prefix: "\(p).feed_forward_w1", from: weights, groupSize: groupSize, bits: bits, mode: mode)
            let w3 = try FastLinear.load(prefix: "\(p).feed_forward_w3", from: weights, groupSize: groupSize, bits: bits, mode: mode)
            let w2 = try FastLinear.load(prefix: "\(p).feed_forward_w2", from: weights, groupSize: groupSize, bits: bits, mode: mode)

            builtDecoder.append(FastVoxtralDecoderLayer(
                attnNormW: attnNormW,
                wq: wq,
                wk: wk,
                wv: wv,
                wo: wo,
                foldedFFNNormW: foldedFFNNormW,
                w1: w1,
                w3: w3,
                w2: w2,
                nHeads: dc.nHeads,
                nKvHeads: dc.nKvHeads,
                headDim: dc.headDim,
                qDim: qDim,
                scale: scale,
                ropeTheta: dc.ropeTheta
            ))
        }
        self.decoderLayers = builtDecoder

        guard let decNormW = weights["decoder.norm.weight"] else {
            throw FastMLXError.missingWeight("decoder.norm.weight")
        }
        self.decoderNormW = decNormW

        // Precompute constant prompt text embeddings [promptLength, dim]
        let promptIds = [config.bosTokenId] + Array(
            repeating: config.streamingPadTokenId,
            count: config.nLeftPadTokens + delayTokens
        )
        self.promptTextEmbeds = tokEmbeddings.embed(MLXArray(promptIds.map(Int32.init)))

        self.wiredTicket = MLXMemoryTuning.makeWiredTicket(bytes: totalFileBytes + 512 * 1024 * 1024)

        var toEval: [MLXArray] = [decoderNormW, promptTextEmbeds]
        toEval.append(contentsOf: encoder.materializedArrays)
        toEval.append(contentsOf: tokEmbeddings.arrays)
        for layer in decoderLayers { toEval.append(contentsOf: layer.arrays) }
        eval(toEval)

        // Build shapeless-compiled L=1 decode segments traced ONCE during warmup (B=1)
        // and reused with ZERO recompilation for any batch size B >= 1.
        let embRef = self.tokEmbeddings
        let layer0 = builtDecoder[0]
        let rmsEps = dc.normEps
        self.compiledEntry = MLX.compile(shapeless: true) { args in
            // args: [tokenId [B, 1], adapterRow [B, 1, dim], posOffset [] int32]
            let residual = embRef.embed(args[0]) + args[1]
            let posOffset = args[2]
            let normed = MLXFast.rmsNorm(residual, weight: layer0.attnNormW, eps: rmsEps)
            var q = MLX.unflatten(layer0.wq(normed), axis: -1, shape: [layer0.nHeads, layer0.headDim]).transposed(0, 2, 1, 3)
            var k = MLX.unflatten(layer0.wk(normed), axis: -1, shape: [layer0.nKvHeads, layer0.headDim]).transposed(0, 2, 1, 3)
            let v = MLX.unflatten(layer0.wv(normed), axis: -1, shape: [layer0.nKvHeads, layer0.headDim]).transposed(0, 2, 1, 3)
            q = MLXFast.RoPE(q, dimensions: layer0.headDim, traditional: true, base: layer0.ropeTheta, scale: 1.0, offset: posOffset)
            k = MLXFast.RoPE(k, dimensions: layer0.headDim, traditional: true, base: layer0.ropeTheta, scale: 1.0, offset: posOffset)
            return [residual, q, k, v]
        }

        var bridges: [@Sendable ([MLXArray]) -> [MLXArray]] = []
        bridges.reserveCapacity(max(0, builtDecoder.count - 1))
        for i in 0..<(builtDecoder.count - 1) {
            let cur = builtDecoder[i]
            let nxt = builtDecoder[i + 1]
            bridges.append(MLX.compile(shapeless: true) { args in
                // args: [residual [B, 1, dim], attnOut [B, nHeads, 1, headDim], posOffset [] int32]
                let residual = args[0]
                let attn = args[1].transposed(0, 2, 1, 3).flattened(start: 2, end: 3)
                let posOffset = args[2]
                let h = residual + cur.wo(attn)
                let ffnNormed = MLXFast.rmsNorm(h, weight: cur.foldedFFNNormW, eps: rmsEps)
                let act = silu(cur.w1(ffnNormed)) * cur.w3(ffnNormed)
                let nextRes = h + cur.w2(act)
                let nextNormed = MLXFast.rmsNorm(nextRes, weight: nxt.attnNormW, eps: rmsEps)
                var q = MLX.unflatten(nxt.wq(nextNormed), axis: -1, shape: [nxt.nHeads, nxt.headDim]).transposed(0, 2, 1, 3)
                var k = MLX.unflatten(nxt.wk(nextNormed), axis: -1, shape: [nxt.nKvHeads, nxt.headDim]).transposed(0, 2, 1, 3)
                let v = MLX.unflatten(nxt.wv(nextNormed), axis: -1, shape: [nxt.nKvHeads, nxt.headDim]).transposed(0, 2, 1, 3)
                q = MLXFast.RoPE(q, dimensions: nxt.headDim, traditional: true, base: nxt.ropeTheta, scale: 1.0, offset: posOffset)
                k = MLXFast.RoPE(k, dimensions: nxt.headDim, traditional: true, base: nxt.ropeTheta, scale: 1.0, offset: posOffset)
                return [nextRes, q, k, v]
            })
        }
        self.compiledBridges = bridges

        let lastLayer = builtDecoder[builtDecoder.count - 1]
        let finalW = SendableMLXArray(value: self.decoderNormW)
        self.compiledExit = MLX.compile(shapeless: true) { args in
            // args: [residual [B, 1, dim], attnOut [B, nHeads, 1, headDim]]
            let residual = args[0]
            let attn = args[1].transposed(0, 2, 1, 3).flattened(start: 2, end: 3)
            let h = residual + lastLayer.wo(attn)
            let ffnNormed = MLXFast.rmsNorm(h, weight: lastLayer.foldedFFNNormW, eps: rmsEps)
            let act = silu(lastLayer.w1(ffnNormed)) * lastLayer.w3(ffnNormed)
            let finalRes = h + lastLayer.w2(act)
            let finalNormed = MLXFast.rmsNorm(finalRes, weight: finalW.value, eps: rmsEps)
            let logits = embRef.asLinear(finalNormed)
            return [logits.argMax(axis: -1)]
        }
    }

    /// Lean warmup: runs encoder + prefill + 1 decode step to compile all shapeless Metal shaders quickly.
    func warmup() async {
        _ = await wiredTicket.start()
        let tinyAudio = MLXArray.zeros([Self.rawAudioLengthPerToken], dtype: .float32)
        _ = transcribe(audio: tinyAudio, maxTokens: 1)
    }

    func releaseMemory() async {
        _ = await wiredTicket.end()
    }

    // MARK: - Public Transcription API

    func transcribe(url: URL) throws -> String {
        let audio = try fastLoadAudioArray(from: url, targetSampleRate: Self.sampleRate)
        let durSec = Float(audio.dim(0)) / Float(Self.sampleRate)
        if durSec > chunkDurationSec {
            let effectiveChunkSec = max(chunkDurationSec, durSec / Float(maxBatchSize))
            let chunks = splitAudioBalanced(
                audio,
                sampleRate: Self.sampleRate,
                maxChunkDuration: effectiveChunkSec,
                minChunkDuration: 1.0
            )
            if chunks.count > 1 {
                return transcribeBatched(chunks: chunks, maxTokens: 4096)
            }
        }
        return transcribe(audio: audio, maxTokens: 4096)
    }

    /// Batched multi-chunk transcription for long audio split at low-energy silence boundaries.
    /// Every chunk has identical promptLength=39 so prefill and decode run in lockstep with
    /// zero left-padding, `.causal` prefill, `.none` decode mask, and shared scalar RoPE offsets.
    private func transcribeBatched(chunks: [MLXArray], maxTokens: Int) -> String {
        let B = chunks.count
        let nLeft = config.nLeftPadTokens
        let nRight = (nDelay + 1) + 5
        let trailingPadSlack = max(0, nRight - nDelay - 2)
        let mult = Self.rawAudioLengthPerToken

        var mels: [MLXArray] = []
        mels.reserveCapacity(B)
        for chunk in chunks {
            let audio1D = chunk.ndim > 1 ? chunk.mean(axis: -1) : chunk
            let nSamples = audio1D.dim(0)
            let alignPad = (mult - (nSamples % mult)) % mult
            let padded = MLX.padded(audio1D, widths: [IntOrPair((nLeft * mult, alignPad + nRight * mult))])
            var mel = melFrontend.voxtralMelSpectrogram(
                padded, globalLogMelMax: config.audioEncodingArgs.globalLogMelMax
            )
            if mel.dim(1) % 2 != 0 { mel = mel[0..., 1...] }
            mels.append(mel)
        }
        let encodedChunks = encoder.encodeBatch(mels)
        let adapterList = encodedChunks.map(\.adapterOut)
        let audioTotals = encodedChunks.map(\.nAudioTotal)

        let maxAudioTotal = audioTotals.max() ?? 0
        let dc = config.decoder
        let dtype = adapterList[0].dtype

        // Right-pad adapter outputs to [B, maxAudioTotal, dim], then transpose to [maxAudioTotal, B, 1, dim]
        var paddedAdapters: [MLXArray] = []
        paddedAdapters.reserveCapacity(B)
        for b in 0..<B {
            let rows = adapterList[b].dim(0)
            if rows < maxAudioTotal {
                let pad = MLXArray.zeros([maxAudioTotal - rows, dc.dim], dtype: dtype)
                paddedAdapters.append(MLX.concatenated([adapterList[b], pad], axis: 0))
            } else {
                paddedAdapters.append(adapterList[b][0..<maxAudioTotal, 0...])
            }
        }
        let stackedAdapters = MLX.stacked(paddedAdapters, axis: 0)  // [B, maxAudioTotal, dim]

        let caches = (0..<dc.nLayers).map { _ in
            FastKVCache(
                batchSize: B,
                nKvHeads: dc.nKvHeads,
                headDim: dc.headDim,
                initialCapacity: 256,
                dtype: dtype,
                slidingWindow: dc.slidingWindow,
                growthBlock: 256
            )
        }

        // Batched prefill: [B, promptLength, dim]
        let prefixEmbeds = stackedAdapters[0..., 0..<promptLength, 0...] + promptTextEmbeds.expandedDimensions(axis: 0)
        let prefillH = runDecoderBatched(prefixEmbeds, startPos: 0, caches: caches)
        let firstLogits = tokEmbeddings.asLinear(prefillH[0..., (promptLength - 1)..<promptLength, 0...])  // [B, 1, vocab]
        var currentTokensArr = firstLogits[0..., 0, 0...].argMax(axis: -1).reshaped(B, 1)
        asyncEvalWithCaches(currentTokensArr, caches: caches)

        var activeAdapters = stackedAdapters
        var activeOrigIdx = Array(0..<B)
        var activeAudioTotals = audioTotals
        var activePadRuns = [Int](repeating: 0, count: B)
        var generated = [[Int]](repeating: [], count: B)
        var stepsRun = 0

        for pos in promptLength..<maxAudioTotal {
            stepsRun += 1
            let currentB = activeOrigIdx.count
            var nextHolder: MLXArray?
            var keepSlots: [Int] = []
            keepSlots.reserveCapacity(currentB)

            autoreleasepool {
                if pos + 1 < maxAudioTotal && stepsRun <= maxTokens {
                    let adapterRow = activeAdapters[0..., pos..<(pos + 1), 0...]
                    let next = decodeOneToken(currentTokensArr, adapterRow: adapterRow, pos: pos, caches: caches)
                    asyncEvalWithCaches(next, caches: caches)
                    nextHolder = next
                }

                let toks = currentTokensArr.flattened().asArray(Int32.self)
                for slot in 0..<currentB {
                    let origIdx = activeOrigIdx[slot]
                    if pos >= activeAudioTotals[slot] {
                        continue
                    }
                    let tok = Int(toks[slot])
                    generated[origIdx].append(tok)
                    if tok == config.streamingPadTokenId {
                        activePadRuns[slot] += 1
                    } else {
                        activePadRuns[slot] = 0
                    }
                    let trailingSilenceDone = (pos >= activeAudioTotals[slot] - trailingPadSlack) && activePadRuns[slot] >= 3
                    if tok == config.eosTokenId || generated[origIdx].count > maxTokens || pos + 1 >= activeAudioTotals[slot] || trailingSilenceDone {
                        continue
                    }
                    keepSlots.append(slot)
                }
            }
            if keepSlots.isEmpty { break }
            guard var next = nextHolder else { break }

            // Compact the active batch whenever any chunk finishes (zero recompilation with shapeless segments).
            if keepSlots.count < currentB {
                let keepIdx = MLXArray(keepSlots.map(Int32.init))
                next = next[keepIdx]
                activeAdapters = activeAdapters[keepIdx]
                for cache in caches {
                    cache.keys = cache.keys[keepIdx]
                    cache.values = cache.values[keepIdx]
                }
                activeAudioTotals = keepSlots.map { activeAudioTotals[$0] }
                activePadRuns = keepSlots.map { activePadRuns[$0] }
                activeOrigIdx = keepSlots.map { activeOrigIdx[$0] }
            }
            currentTokensArr = next
        }

        return generated.map { toks -> String in
            var cleaned = toks
            if cleaned.last == config.eosTokenId { _ = cleaned.popLast() }
            return tokenizer.decode(tokenIds: cleaned).trimmingCharacters(in: .whitespacesAndNewlines)
        }.filter { !$0.isEmpty }.joined(separator: " ")
    }

    @inline(__always)
    private func runDecoderBatched(_ embeds: MLXArray, startPos: Int, caches: [FastKVCache]) -> MLXArray {
        let L = embeds.dim(1)
        let mask: MLXFast.ScaledDotProductAttentionMaskMode = (L == 1) ? .none : .causal
        var residual = embeds
        var normed = MLXFast.rmsNorm(residual, weight: decoderLayers[0].attnNormW, eps: config.decoder.normEps)
        let lastIdx = decoderLayers.count - 1
        for i in 0..<decoderLayers.count {
            let nextW = (i < lastIdx) ? decoderLayers[i + 1].attnNormW : decoderNormW
            let out = decoderLayers[i].forwardBatched(
                residual: residual,
                normed: normed,
                startPos: startPos,
                mask: mask,
                cache: caches[i],
                nextNormW: nextW
            )
            residual = out.residual
            normed = out.nextNormed
        }
        return normed
    }

    func transcribe(audio: MLXArray, maxTokens: Int = 4096) -> String {
        let audio1D = audio.ndim > 1 ? audio.mean(axis: -1) : audio

        // 1. Streaming pad + Mel spectrogram (pure GPU)
        let nLeft = config.nLeftPadTokens
        let nRight = (nDelay + 1) + 5
        let trailingPadSlack = max(0, nRight - nDelay - 2)
        let mult = Self.rawAudioLengthPerToken
        let nSamples = audio1D.dim(0)
        let alignPad = (mult - (nSamples % mult)) % mult
        let leftPad = nLeft * mult
        let rightPad = alignPad + nRight * mult
        let padded = MLX.padded(audio1D, widths: [IntOrPair((leftPad, rightPad))])

        var mel = melFrontend.voxtralMelSpectrogram(
            padded, globalLogMelMax: config.audioEncodingArgs.globalLogMelMax
        )
        if mel.dim(1) % 2 != 0 {
            mel = mel[0..., 1...]
        }

        // 2. Audio Encoder
        let (adapterOut, nAudioTotal) = encoder.encode(mel)

        // 3. Decoder Prefill (incremental 256-step KV growth avoids oversized early buffers)
        let dc = config.decoder
        let caches = (0..<dc.nLayers).map { _ in
            FastKVCache(
                nKvHeads: dc.nKvHeads,
                headDim: dc.headDim,
                initialCapacity: 256,
                dtype: adapterOut.dtype,
                slidingWindow: dc.slidingWindow,
                growthBlock: 256
            )
        }

        let prefixEmbeds = adapterOut[0..<promptLength, 0...] + promptTextEmbeds
        let prefillH = runDecoder(prefixEmbeds, startPos: 0, caches: caches)
        let firstLogits = tokEmbeddings.asLinear(prefillH[(promptLength - 1)..<promptLength, 0...]).squeezed(axis: 0)
        var currentTokenArr = firstLogits.argMax(axis: -1).reshaped(1, 1)
        asyncEvalWithCaches(currentTokenArr, caches: caches)

        // 4. True double-buffered GPU/CPU pipelined autoregressive decode loop with shapeless compiled segments
        var generated: [Int] = []
        let expectedSteps = max(0, nAudioTotal - promptLength)
        generated.reserveCapacity(expectedSteps)
        let adapterRows = adapterOut.dim(0)
        let zeroRow = MLXArray.zeros([1, 1, dc.dim], dtype: adapterOut.dtype)
        var trailingPadRun = 0

        for pos in promptLength..<nAudioTotal {
            var shouldStop = false
            var nextHolder: MLXArray?
            autoreleasepool {
                let shouldEnqueueNext = (pos + 1 < nAudioTotal) && (generated.count + 1 <= maxTokens)
                if shouldEnqueueNext {
                    let adapterRow = (pos < adapterRows) ? adapterOut[pos..<(pos + 1), 0...].expandedDimensions(axis: 0) : zeroRow
                    let next = decodeOneToken(currentTokenArr, adapterRow: adapterRow, pos: pos, caches: caches)
                    asyncEvalWithCaches(next, caches: caches)
                    nextHolder = next
                }

                let token = currentTokenArr.item(Int.self)
                generated.append(token)
                if token == config.streamingPadTokenId {
                    trailingPadRun += 1
                } else {
                    trailingPadRun = 0
                }
                let trailingSilenceDone = (pos >= nAudioTotal - trailingPadSlack) && trailingPadRun >= 3

                if token == config.eosTokenId || generated.count > maxTokens || pos + 1 == nAudioTotal || trailingSilenceDone {
                    shouldStop = true
                    return
                }
            }
            if shouldStop { break }
            guard let next = nextHolder else { break }
            currentTokenArr = next
        }

        if generated.last == config.eosTokenId {
            _ = generated.popLast()
        }

        return tokenizer.decode(tokenIds: generated).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    @inline(__always)
    private func decodeOneToken(
        _ tokenArr: MLXArray,
        adapterRow: MLXArray,
        pos: Int,
        caches: [FastKVCache]
    ) -> MLXArray {
        let posArr = MLXArray(Int32(pos))
        var seg = compiledEntry([tokenArr, adapterRow, posArr])
        var residual = seg[0]
        var q = seg[1]
        var k = seg[2]
        var v = seg[3]

        let lastIdx = decoderLayers.count - 1
        let scale = decoderLayers[0].scale
        for i in 0..<lastIdx {
            let (kFull, vFull) = caches[i].update(keys: k, values: v)
            let attn = MLXFast.scaledDotProductAttention(
                queries: q, keys: kFull, values: vFull, scale: scale, mask: .none
            )
            seg = compiledBridges[i]([residual, attn, posArr])
            residual = seg[0]
            q = seg[1]
            k = seg[2]
            v = seg[3]
        }

        let (kFull, vFull) = caches[lastIdx].update(keys: k, values: v)
        let attn = MLXFast.scaledDotProductAttention(
            queries: q, keys: kFull, values: vFull, scale: scale, mask: .none
        )
        return compiledExit([residual, attn])[0]
    }

    @inline(__always)
    private func runDecoder(_ embeds: MLXArray, startPos: Int, caches: [FastKVCache]) -> MLXArray {
        let L = embeds.dim(0)
        let mask: MLXFast.ScaledDotProductAttentionMaskMode = (L == 1) ? .none : .causal
        var residual = embeds
        var normed = MLXFast.rmsNorm(residual, weight: decoderLayers[0].attnNormW, eps: config.decoder.normEps)
        let lastIdx = decoderLayers.count - 1
        for i in 0..<decoderLayers.count {
            let nextW = (i < lastIdx) ? decoderLayers[i + 1].attnNormW : decoderNormW
            let out = decoderLayers[i].forward(
                residual: residual,
                normed: normed,
                startPos: startPos,
                mask: mask,
                cache: caches[i],
                nextNormW: nextW
            )
            residual = out.residual
            normed = out.nextNormed
        }
        return normed
    }

    // MARK: - Helpers

    private static func numDelayTokens(_ delayMs: Int) -> Int {
        let delayLen = Int(Double(delayMs) / 1000.0 * Double(sampleRate))
        let frames: Int = (delayLen % hopLength != 0)
            ? Int(ceil(Double(delayLen) / Double(hopLength) - 1.0))
            : delayLen / hopLength
        return Int(ceil(Double(frames) / Double(audioLengthPerToken)))
    }

    private static func sanitize(weights: [String: MLXArray]) -> [String: MLXArray] {
        var newWeights: [String: MLXArray] = [:]
        newWeights.reserveCapacity(weights.count)

        let encPrefix = "mm_streams_embeddings.embedding_module.whisper_encoder"
        let adapterPrefix = "mm_streams_embeddings.embedding_module"
        let tokEmbKey = "mm_streams_embeddings.embedding_module.tok_embeddings.weight"

        for (key, value) in weights {
            var v = value
            var mapped: String?

            if key == tokEmbKey {
                mapped = "decoder.tok_embeddings.weight"
            } else if key == "norm.weight" {
                mapped = "decoder.norm.weight"
            } else if key.hasPrefix("\(encPrefix).conv_layers.") {
                let rest = String(key.dropFirst("\(encPrefix).conv_layers.".count))
                let parts = rest.split(separator: ".", maxSplits: 2, omittingEmptySubsequences: false)
                if parts.count == 3 {
                    let layerIdx = String(parts[0])
                    let param = String(parts[2])
                    mapped = "encoder.conv_layers_\(layerIdx)_conv.conv.\(param)"
                    if param == "weight" && v.ndim == 3 {
                        v = v.transposed(0, 2, 1)
                    }
                }
            } else if key.hasPrefix("\(encPrefix).transformer.layers.") {
                let rest = String(key.dropFirst("\(encPrefix).transformer.layers.".count))
                let parts = rest.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
                if parts.count == 2 {
                    let layerIdx = String(parts[0])
                    var paramPath = String(parts[1])
                    paramPath = paramPath.replacingOccurrences(of: "feed_forward.w1.", with: "feed_forward_w1.")
                    paramPath = paramPath.replacingOccurrences(of: "feed_forward.w2.", with: "feed_forward_w2.")
                    paramPath = paramPath.replacingOccurrences(of: "feed_forward.w3.", with: "feed_forward_w3.")
                    mapped = "encoder.transformer_layers.\(layerIdx).\(paramPath)"
                }
            } else if key.hasPrefix("\(encPrefix).transformer.norm.") {
                let rest = String(key.dropFirst("\(encPrefix).transformer.norm.".count))
                mapped = "encoder.transformer_norm.\(rest)"
            } else if key.hasPrefix("\(adapterPrefix).audio_language_projection.") {
                let rest = String(key.dropFirst("\(adapterPrefix).audio_language_projection.".count))
                let parts = rest.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
                if parts.count == 2 {
                    mapped = "encoder.audio_language_projection_\(parts[0]).\(parts[1])"
                }
            } else if key.hasPrefix("layers.") {
                let rest = String(key.dropFirst("layers.".count))
                let parts = rest.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
                if parts.count == 2 {
                    let layerIdx = String(parts[0])
                    var paramPath = String(parts[1])
                    paramPath = paramPath.replacingOccurrences(of: "feed_forward.w1.", with: "feed_forward_w1.")
                    paramPath = paramPath.replacingOccurrences(of: "feed_forward.w2.", with: "feed_forward_w2.")
                    paramPath = paramPath.replacingOccurrences(of: "feed_forward.w3.", with: "feed_forward_w3.")
                    paramPath = paramPath.replacingOccurrences(of: "ada_rms_norm_t_cond.0.", with: "ada_rms_norm_t_cond.ada_down.")
                    paramPath = paramPath.replacingOccurrences(of: "ada_rms_norm_t_cond.2.", with: "ada_rms_norm_t_cond.ada_up.")
                    mapped = "decoder.layers.\(layerIdx).\(paramPath)"
                }
            }

            newWeights[mapped ?? key] = v
        }

        guard let dtype = newWeights["encoder.conv_layers_0_conv.conv.weight"]?.dtype else {
            return newWeights
        }
        return newWeights.mapValues { $0.dtype == .float32 ? $0.asType(dtype) : $0 }
    }
}
