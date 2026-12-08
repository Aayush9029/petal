import Foundation
import MLX
@testable import MLXClient
import MLXNN
import Testing

@Suite
struct FastMLXTokenizerTests {
    @Test
    func fastQwen3TokenizerDecodesByteLevelBPEAndAddedTokens() throws {
        let dir = URL.temporaryDirectory.appending(path: "petal-qwen3-tok-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // "Hello", " world" ("Ġ" = U+0120 maps to space 0x20), "!" and escaped quote "\"", plus UTF-8 byte sequence for "é" (0xC3 0xA9 -> "Ã©")
        let vocabJSON = """
        {
          "Hello": 0,
          "\\u0120world": 1,
          "!": 2,
          "\\\"": 3,
          "\\u00c3\\u00a9": 4
        }
        """
        let configJSON = """
        {
          "added_tokens_decoder": {
            "151704": { "content": "<asr_text>" }
          }
        }
        """
        try Data(vocabJSON.utf8).write(to: dir.appending(path: "vocab.json"))
        try Data(configJSON.utf8).write(to: dir.appending(path: "tokenizer_config.json"))

        let tokenizer = try FastQwen3Tokenizer(modelDir: dir)
        #expect(tokenizer.decode(tokens: [0, 1, 2]) == "Hello world!")
        #expect(tokenizer.decode(tokens: [151704, 0, 1, 3]) == "<asr_text>Hello world\"")
        #expect(tokenizer.decode(tokens: [4]) == "é")
        #expect(tokenizer.tokenId(for: "Hello") == 0)
        #expect(tokenizer.tokenId(for: "missing") == nil)
    }

    @Test
    func fastQwen3TokenizerFallsBackToTokenizerJSONAddedTokens() throws {
        let dir = URL.temporaryDirectory.appending(path: "petal-qwen3-tok-v5-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let vocabJSON = """
        {
          "Hello": 0,
          "\\u0120world": 1
        }
        """
        let configJSON = """
        {
          "tokenizer_class": "TokenizersBackend"
        }
        """
        let tokenizerJSON = """
        {
          "added_tokens": [
            { "id": 151704, "content": "<asr_text>" }
          ]
        }
        """
        try Data(vocabJSON.utf8).write(to: dir.appending(path: "vocab.json"))
        try Data(configJSON.utf8).write(to: dir.appending(path: "tokenizer_config.json"))
        try Data(tokenizerJSON.utf8).write(to: dir.appending(path: "tokenizer.json"))

        let tokenizer = try FastQwen3Tokenizer(modelDir: dir)
        #expect(tokenizer.decode(tokens: [151704, 0, 1]) == "<asr_text>Hello world")
    }

    @Test
    func fastTekkenTokenizerDecodesBase64VocabAndSkipsSpecialTokens() throws {
        let dir = URL.temporaryDirectory.appending(path: "petal-tekken-tok-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let helloB64 = Data("Hello".utf8).base64EncodedString()
        let spaceWorldB64 = Data(" world".utf8).base64EncodedString()
        let cafeB64 = Data(" café".utf8).base64EncodedString()

        let tekkenJSON = """
        {
          "config": {
            "default_num_special_tokens": 100
          },
          "vocab": [
            {"rank": 0, "token_bytes": "\(helloB64)", "token_str": "Hello"},
            {"rank": 1, "token_bytes": "\(spaceWorldB64)", "token_str": " world"},
            {"rank": 2, "token_bytes": "\(cafeB64)", "token_str": " café"}
          ],
          "special_tokens": [
            {"rank": 0, "token_str": "<unk>"},
            {"rank": 1, "token_str": "<s>"},
            {"rank": 2, "token_str": "</s>"},
            {"rank": 32, "token_str": "[STREAMING_PAD]"}
          ]
        }
        """
        try Data(tekkenJSON.utf8).write(to: dir.appending(path: "tekken.json"))

        let tokenizer = try FastTekkenTokenizer(modelDir: dir)
        #expect(tokenizer.nSpecial == 100)
        #expect(tokenizer.decode(tokenIds: [1, 32, 100, 32, 101, 102, 2]) == "Hello world café")
    }

    @Test
    func fusedDecoderQKVAndGateUpMatchUnfusedForQuantizedAndDense() throws {
        let hidden = 256
        let numHeads = 4
        let numKvHeads = 2
        let headDim = 64
        let qDim = numHeads * headDim     // 256
        let kvDim = numKvHeads * headDim  // 128
        let intermediate = 512

        MLXRandom.seed(42)
        let wq = MLXRandom.normal([qDim, hidden], dtype: .bfloat16) * Float(0.05)
        let wk = MLXRandom.normal([kvDim, hidden], dtype: .bfloat16) * Float(0.05)
        let wv = MLXRandom.normal([kvDim, hidden], dtype: .bfloat16) * Float(0.05)
        let wg = MLXRandom.normal([intermediate, hidden], dtype: .bfloat16) * Float(0.05)
        let wu = MLXRandom.normal([intermediate, hidden], dtype: .bfloat16) * Float(0.05)

        func makePair(quantized: Bool) throws -> (
            unfused: (q: FastLinear, k: FastLinear, v: FastLinear, g: FastLinear, u: FastLinear),
            fused: (qkv: FastLinear, gu: FastLinear)
        ) {
            func wrap(_ w: MLXArray) -> FastLinear {
                if quantized {
                    let (qw, qs, qb) = MLX.quantized(w, groupSize: 64, bits: 8, mode: .affine)
                    return .quantized(weight: qw, scales: qs, biases: qb, bias: nil, groupSize: 64, bits: 8, mode: .affine)
                }
                return .dense(weight: w, bias: nil)
            }
            let q = wrap(wq), k = wrap(wk), v = wrap(wv), g = wrap(wg), u = wrap(wu)
            let qkv = try FastLinear.fuse([q, k, v])
            let gu = try FastLinear.fuse([g, u])
            eval(q.arrays + k.arrays + v.arrays + g.arrays + u.arrays + qkv.arrays + gu.arrays)
            return ((q, k, v, g, u), (qkv, gu))
        }

        for quantized in [false, true] {
            let (unfused, fused) = try makePair(quantized: quantized)

            let compiledFused = MLX.compile { args -> [MLXArray] in
                let x = args[0]
                let qkvParts = MLX.split(fused.qkv(x), indices: [qDim, qDim + kvDim], axis: -1)
                let q = MLX.unflatten(qkvParts[0], axis: -1, shape: [numHeads, headDim])
                let k = MLX.unflatten(qkvParts[1], axis: -1, shape: [numKvHeads, headDim])
                let v = MLX.unflatten(qkvParts[2], axis: -1, shape: [numKvHeads, headDim])
                let guParts = MLX.split(fused.gu(x), parts: 2, axis: -1)
                let act = silu(guParts[0]) * guParts[1]
                return [q, k, v, act]
            }

            // Exercise both B=1 and B=3 (matching warmup + multi-chunk decode cache transitions) and L=1 / L=16
            for (b, l) in [(1, 1), (3, 1), (2, 1), (1, 16)] {
                let x = MLXRandom.normal([b, l, hidden], dtype: .bfloat16)
                let refQ = MLX.unflatten(unfused.q(x), axis: -1, shape: [numHeads, headDim])
                let refK = MLX.unflatten(unfused.k(x), axis: -1, shape: [numKvHeads, headDim])
                let refV = MLX.unflatten(unfused.v(x), axis: -1, shape: [numKvHeads, headDim])
                let refAct = silu(unfused.g(x)) * unfused.u(x)

                let out = compiledFused([x])
                eval(refQ, refK, refV, refAct, out[0], out[1], out[2], out[3])

                #expect(out[0].shape == refQ.shape)
                #expect(out[1].shape == refK.shape)
                #expect(out[2].shape == refV.shape)
                #expect(out[3].shape == refAct.shape)

                let maxDiffQ = MLX.abs(out[0].asType(.float32) - refQ.asType(.float32)).max().item(Float.self)
                let maxDiffK = MLX.abs(out[1].asType(.float32) - refK.asType(.float32)).max().item(Float.self)
                let maxDiffV = MLX.abs(out[2].asType(.float32) - refV.asType(.float32)).max().item(Float.self)
                let maxDiffAct = MLX.abs(out[3].asType(.float32) - refAct.asType(.float32)).max().item(Float.self)

                #expect(maxDiffQ < 1e-2, "quantized=\(quantized) B=\(b) L=\(l) maxDiffQ=\(maxDiffQ)")
                #expect(maxDiffK < 1e-2, "quantized=\(quantized) B=\(b) L=\(l) maxDiffK=\(maxDiffK)")
                #expect(maxDiffV < 1e-2, "quantized=\(quantized) B=\(b) L=\(l) maxDiffV=\(maxDiffV)")
                #expect(maxDiffAct < 1e-2, "quantized=\(quantized) B=\(b) L=\(l) maxDiffAct=\(maxDiffAct)")
            }
        }
    }

    @Test
    func unifiedEncoderWindowMaskMatchesSeparateFullAndTailPasses() {
        let dModel = 128
        let numHeads = 4
        let headDim = dModel / numHeads
        let scale = pow(Float(headDim), -0.5)
        let fullWindowTokens = 104
        let tailTokens = 37
        let totalTokens = fullWindowTokens + tailTokens

        MLXRandom.seed(123)
        let qkv = FastLinear.dense(
            weight: MLXRandom.normal([3 * dModel, dModel], dtype: .float32) * Float(0.05),
            bias: MLXRandom.normal([3 * dModel], dtype: .float32) * Float(0.01)
        )
        let outProj = FastLinear.dense(
            weight: MLXRandom.normal([dModel, dModel], dtype: .float32) * Float(0.05),
            bias: MLXRandom.normal([dModel], dtype: .float32) * Float(0.01)
        )
        let lnW = MLXArray.ones([dModel], dtype: .float32)
        let lnB = MLXArray.zeros([dModel], dtype: .float32)
        let hidden = MLXRandom.normal([totalTokens, dModel], dtype: .float32)

        func runBlock(_ batchIn: MLXArray, mask: MLXFast.ScaledDotProductAttentionMaskMode) -> MLXArray {
            let b = batchIn.dim(0)
            let l = batchIn.dim(1)
            let normed = MLXFast.layerNorm(batchIn, weight: lnW, bias: lnB, eps: 1e-5)
            let proj = qkv(normed)
            let q = proj[0..., 0..., 0..<dModel].reshaped(b, l, numHeads, headDim).transposed(0, 2, 1, 3)
            let k = proj[0..., 0..., dModel..<(2 * dModel)].reshaped(b, l, numHeads, headDim).transposed(0, 2, 1, 3)
            let v = proj[0..., 0..., (2 * dModel)..<(3 * dModel)].reshaped(b, l, numHeads, headDim).transposed(0, 2, 1, 3)
            let attn = MLXFast.scaledDotProductAttention(queries: q, keys: k, values: v, scale: scale, mask: mask)
                .transposed(0, 2, 1, 3).reshaped(b, l, dModel)
            return batchIn + outProj(attn)
        }

        // Reference: separate full and tail passes with mask: .none
        let sepFull = runBlock(hidden[0..<fullWindowTokens].reshaped(1, fullWindowTokens, dModel), mask: .none)
            .reshaped(fullWindowTokens, dModel)
        let sepTail = runBlock(hidden[fullWindowTokens..<totalTokens].expandedDimensions(axis: 0), mask: .none)
            .squeezed(axis: 0)
        let separateOut = MLX.concatenated([sepFull, sepTail], axis: 0)

        // Unified: pad tail to fullWindowTokens and mask out padded keys via boolean mask
        let padTokens = fullWindowTokens - tailTokens
        let padded = MLX.padded(hidden, widths: [IntOrPair((0, padTokens)), IntOrPair((0, 0))])
            .reshaped(2, fullWindowTokens, dModel)
        let validLens = MLXArray([Int32(fullWindowTokens), Int32(tailTokens)]).reshaped(2, 1, 1, 1)
        let kPos = MLXArray(Int32(0)..<Int32(fullWindowTokens)).reshaped(1, 1, 1, fullWindowTokens)
        let keyMask = kPos .< validLens
        let unifiedOut = runBlock(padded, mask: .array(keyMask))
            .reshaped(2 * fullWindowTokens, dModel)[0..<totalTokens]

        eval(separateOut, unifiedOut)
        let maxDiff = MLX.abs(separateOut - unifiedOut).max().item(Float.self)
        #expect(!maxDiff.isNaN)
        #expect(maxDiff < 1e-4, "maxDiff=\(maxDiff)")
    }
}
