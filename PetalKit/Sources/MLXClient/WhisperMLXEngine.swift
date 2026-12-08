import Accelerate
import AVFoundation
import CoreML
import CoreVideo
import FluidAudio
import Foundation
import MLX

/// High-performance heterogeneous ANE + MLX engine for Whisper Large V3 Turbo.
///
/// Architecture:
/// - **AudioEncoder**:
///   - Single-chunk recordings (<= 30s) run `AudioEncoder.mlmodelc` on the Apple Neural Engine
///     (ANE) using reusable IOSurface-backed `CVPixelBuffer` inputs and `outputBackings` (~285ms).
///   - For single-chunk recordings <= ~23s, post-encoder tail-sink compaction retains all speech
///     frames plus post-speech margin and the trailing 64 encoder attention-sink frames, cutting
///     cross-KV projection and cross-attention traffic proportionally while preserving full 30s
///     encoder calibration.
///   - Multi-chunk recordings (> 30s) encode chunks in parallel across **both** ANE (CoreML) and
///     MLX GPU (8-bit `AudioEncoder`) via atomic work-stealing.
/// - **MLX TextDecoder**: Loads the exact weights from `TextDecoder.mlmodelc` (`model.mil` +
///   `weight.bin`) into MLX with fused QKV/cross-KV projections, native 4-bit `quantizedMM`,
///   step-grown pre-allocated self-KV cache, **cached 4-bit quantized cross-attention K/V**
///   (with pre-padded K/V_T and compiled masked softmax — 6.2x faster than FP16 SDPA at B=4 and
///   1.5x faster at B=1), batched SOT `noSpeechProb` silence filtering, and dynamic batch compaction.
/// - **Concurrent Load & Warmup**: Loads and warms up ANE and all MLX shaders concurrently in `init()`.
final class WhisperMLXEngine: @unchecked Sendable {
    struct DecodeConfig: Sendable {
        var withoutTimestamps: Bool = true
        var maxTokensPerWindow: Int = 224
        var maxBatchSize: Int = 8
        var compressionRatioThreshold: Float = 2.4
        var logProbThreshold: Float = -1.0
        var noSpeechThreshold: Float = 0.85
        var fallbackTemperatures: [Float] = [0.2, 0.4, 0.6]
        var useSuppressTokens: Bool = true
        var suppressBlank: Bool = true
    }

    private static let sampleRate = 16_000
    private static let windowSamples = 480_000 // 30 seconds at 16 kHz
    private static let encoderFrames = 1500
    private static let paddedEncoderFrames = 1536 // Next multiple of 64 above 1500
    private static let numHeads = 20
    private static let headDim = 64
    private static let attnScale: Float = 0.125 // 1 / sqrt(64)
    private static let crossKVBits = 4
    private static let crossKVGroupSize = 64

    private let mel: WhisperCoreMLWeightLoader.MelWeights
    private let coreMLEncoder: MLModel
    private let encoderInputBuffer: MLMultiArray
    private let encoderOutputBacking: MLMultiArray
    private let encoderPredictionOptions: MLPredictionOptions
    private let mlxEncoder: WhisperCoreMLWeightLoader.EncoderWeights
    private let decoder: WhisperCoreMLWeightLoader.DecoderWeights
    private let tokenizer: WhisperTokenizerFast
    private let decodeConfig: DecodeConfig

    // Precomputed static GPU masks
    private let baseSuppressMaskNoTimestamps: MLXArray
    private let beginSuppressMaskNoTimestamps: MLXArray
    private let baseSuppressMaskWithTimestamps: MLXArray
    private let beginSuppressMaskWithTimestamps: MLXArray
    private let crossMask1536: MLXArray

    private static let compiledGelu: @Sendable (MLXArray) -> MLXArray = compile(shapeless: true) { x in
        let x32 = x.asType(.float32)
        return (x32 * Float(0.5) * (Float(1.0) + erf(x32 * Float(0.7071067811865475)))).asType(x.dtype)
    }

    private static let compiledSoftmax: @Sendable (MLXArray) -> MLXArray = compile(shapeless: true) { scores in
        softMax(scores.asType(.float32) * Float(0.125), axis: -1).asType(.float16)
    }

    private static let compiledMaskedSoftmax: @Sendable ([MLXArray]) -> [MLXArray] = compile(shapeless: true) { args in
        let scaled = args[0].asType(.float32) * Float(0.125) + args[1]
        return [softMax(scaled, axis: -1).asType(.float16)]
    }

    private static let compiledGreedySample: @Sendable ([MLXArray]) -> [MLXArray] = compile(shapeless: true) { inputs in
        let logits = inputs[0] // [B, V] fp16
        let mask = inputs[1]   // [V] fp32
        let masked = logits.asType(.float32) + mask
        let tokens = argMax(masked, axis: -1).asType(.int32)
        let maxLogits = max(masked, axis: -1)
        let lse = logSumExp(masked, axis: -1)
        return [tokens, maxLogits - lse]
    }

    init(
        modelDirectory: URL,
        tokenizerDirectory: URL,
        quantConfig: WhisperCoreMLWeightLoader.QuantizationConfig = .defaultConfig,
        decodeConfig: DecodeConfig = DecodeConfig()
    ) throws {
        self.decodeConfig = decodeConfig

        // Pre-allocate reusable IOSurface-backed CVPixelBuffer MLMultiArrays for zero-copy ANE I/O.
        let encInput = try Self.makeIOSurfaceFP16Array(shape: [1, 128, 1, 3000])
        let encOutput = try Self.makeIOSurfaceFP16Array(shape: [1, 1280, 1, 1500])
        let predOpts = MLPredictionOptions()
        predOpts.outputBackings = ["encoder_output_embeds": encOutput]
        self.encoderInputBuffer = encInput
        self.encoderOutputBacking = encOutput
        self.encoderPredictionOptions = predOpts

        // Load and warm up ANE AudioEncoder concurrently with MLX models & tokenizer.
        let encoderURL = modelDirectory.appending(path: "AudioEncoder.mlmodelc")
        let group = DispatchGroup()
        nonisolated(unsafe) var loadedEncoder: Result<MLModel, Error>?
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let cfg = MLModelConfiguration()
                cfg.computeUnits = .cpuAndNeuralEngine
                let model = try MLModel(contentsOf: encoderURL, configuration: cfg)
                let provider = try MLDictionaryFeatureProvider(dictionary: ["melspectrogram_features": encInput])
                _ = try model.prediction(from: provider, options: predOpts)
                loadedEncoder = .success(model)
            } catch {
                loadedEncoder = .failure(error)
            }
            group.leave()
        }

        // Load tokenizer, mel, MLX 8-bit encoder, and MLX 4-bit decoder while ANE loads & warms up.
        let tok = try WhisperTokenizerFast(tokenizerDirectory: tokenizerDirectory)
        let melWeights = try WhisperCoreMLWeightLoader.loadMel(from: modelDirectory)
        let encWeights = try WhisperCoreMLWeightLoader.loadEncoder(from: modelDirectory, config: quantConfig)
        let decWeights = try WhisperCoreMLWeightLoader.loadDecoder(from: modelDirectory, config: quantConfig)

        let (suppressIds, beginSuppressIds) = Self.loadSuppressTokens(from: modelDirectory)
        let vocabSize = WhisperTokenizerFast.vocabSize
        let negInf: Float = -1e9

        var noTsMask = [Float](repeating: 0, count: vocabSize)
        var withTsMask = [Float](repeating: 0, count: vocabSize)
        if decodeConfig.useSuppressTokens {
            for id in suppressIds where id >= 0 && id < vocabSize {
                noTsMask[id] = negInf
                withTsMask[id] = negInf
            }
        }
        for id in (WhisperTokenizerFast.eotToken + 1)..<vocabSize {
            noTsMask[id] = negInf
        }
        for id in (WhisperTokenizerFast.eotToken + 1)..<WhisperTokenizerFast.timestampBeginToken {
            withTsMask[id] = negInf
        }
        var beginNoTsMask = noTsMask
        var beginWithTsMask = withTsMask
        if decodeConfig.suppressBlank {
            for id in beginSuppressIds where id >= 0 && id < vocabSize {
                beginNoTsMask[id] = negInf
                beginWithTsMask[id] = negInf
            }
        }

        var mask1536Host = [Float](repeating: 0, count: Self.paddedEncoderFrames)
        for j in Self.encoderFrames..<Self.paddedEncoderFrames {
            mask1536Host[j] = negInf
        }

        self.tokenizer = tok
        self.mel = melWeights
        self.mlxEncoder = encWeights
        self.decoder = decWeights
        self.baseSuppressMaskNoTimestamps = MLXArray(noTsMask)
        self.beginSuppressMaskNoTimestamps = MLXArray(beginNoTsMask)
        self.baseSuppressMaskWithTimestamps = MLXArray(withTsMask)
        self.beginSuppressMaskWithTimestamps = MLXArray(beginWithTsMask)
        self.crossMask1536 = MLXArray(mask1536Host)

        // Warm up ALL MLX encoder + B=1/B=2 quantized-cross-KV decoder kernels while ANE finishes.
        let dummyMel = MLXArray.zeros([1, 128, 64], dtype: .float16)
        let warmEnc = Self.runMLXEncoder(melNCHW: dummyMel, encoder: encWeights)

        let dummyEnc1 = MLXArray.zeros([1, 64, 1280], dtype: .float16)
        let dummyQCKV1 = Self.buildQuantizedCrossKV(encoderOutput: dummyEnc1, layers: decWeights.layers, mask1536: self.crossMask1536)
        let cache1 = SelfAttentionCache(layerCount: decWeights.layers.count)
        let sot1 = MLXArray([Int32(WhisperTokenizerFast.sotToken)], [1, 1])
        let warmLogits1 = Self.runDecoderStep(tokens: sot1, cache: cache1, qCrossKV: dummyQCKV1, decoder: decWeights)
        let warmSample1 = Self.compiledGreedySample([warmLogits1, baseSuppressMaskNoTimestamps])

        let dummyEnc2 = MLXArray.zeros([2, 64, 1280], dtype: .float16)
        let dummyQCKV2 = Self.buildQuantizedCrossKV(encoderOutput: dummyEnc2, layers: decWeights.layers, mask1536: self.crossMask1536, forceMask: MLXArray([Float](repeating: 0, count: 64)))
        let cache2 = SelfAttentionCache(layerCount: decWeights.layers.count)
        let prefill2 = MLXArray([Int32](repeating: Int32(WhisperTokenizerFast.sotToken), count: 6), [2, 3])
        let warmLogits2 = Self.runDecoderStep(tokens: prefill2, cache: cache2, qCrossKV: dummyQCKV2, decoder: decWeights)
        let warmSample2 = Self.compiledGreedySample([warmLogits2, baseSuppressMaskNoTimestamps])

        eval(
            baseSuppressMaskNoTimestamps,
            beginSuppressMaskNoTimestamps,
            baseSuppressMaskWithTimestamps,
            beginSuppressMaskWithTimestamps,
            crossMask1536,
            warmEnc,
            warmSample1[0],
            warmSample2[0]
        )
        Memory.clearCache()

        group.wait()
        switch loadedEncoder {
        case let .success(model):
            self.coreMLEncoder = model
        case let .failure(error):
            throw error
        case nil:
            throw WhisperCoreMLWeightLoader.LoaderError.missingFile(encoderURL.path)
        }
    }

    // MARK: - Public Transcription

    func transcribe(url: URL, languageCode: String?) throws -> String {
        let samples = try Self.loadAudioSamples16kMono(from: url)
        guard !samples.isEmpty else { return "" }
        return try transcribe(samples: samples, languageCode: languageCode)
    }

    func transcribe(samples: [Float], languageCode: String?) throws -> String {
        try Task.checkCancellation()
        let chunks = Self.splitIntoChunks(samples: samples)
        guard !chunks.isEmpty else { return "" }

        let fixedLangToken: Int? = languageCode.flatMap { tokenizer.languageToken(for: $0) }

        // Single-chunk fast path (<= 30s).
        if chunks.count == 1 {
            let (text, _) = try transcribeSingleChunk(chunk: chunks[0], languageToken: fixedLangToken)
            Memory.clearCache()
            return text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }

        // Multi-chunk (>30s): dual-engine parallel encoding (ANE + MLX GPU) + Q4 cross-KV batched decoding.
        var resolvedLangToken = fixedLangToken
        var allTexts: [String] = []
        allTexts.reserveCapacity(chunks.count)
        let maxBatch = max(2, decodeConfig.maxBatchSize)
        var chunkIndex = 0

        do {
            while chunkIndex < chunks.count {
                try Task.checkCancellation()
                let batchEnd = min(chunks.count, chunkIndex + maxBatch)
                let batchChunks = Array(chunks[chunkIndex..<batchEnd])
                chunkIndex = batchEnd

                if batchChunks.count == 1 {
                    let (text, detected) = try transcribeSingleChunk(
                        chunk: batchChunks[0],
                        languageToken: resolvedLangToken
                    )
                    if resolvedLangToken == nil { resolvedLangToken = detected }
                    if !text.isEmpty { allTexts.append(text) }
                    continue
                }

                let qCrossKV = try encodeAndBuildCrossKVParallel(chunks: batchChunks)

                let (batchTexts, detected) = try decodeBatchWindows(
                    batchCount: batchChunks.count,
                    qCrossKV: qCrossKV,
                    languageToken: resolvedLangToken
                )
                if resolvedLangToken == nil { resolvedLangToken = detected }
                for text in batchTexts where !text.isEmpty {
                    allTexts.append(text)
                }
            }
        } catch {
            Memory.clearCache()
            throw error
        }

        Memory.clearCache()
        return allTexts.joined(separator: " ")
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }

    private func transcribeSingleChunk(
        chunk: [Float],
        languageToken: Int?
    ) throws -> (text: String, detectedLanguageToken: Int) {
        let melNCHW = computeLogMelSingle(chunk: chunk)
        let encFull = try encodeSingleChunkOnANE(melNCHW: melNCHW)
        let encCompacted = Self.compactEncoderOutput(encFull, sampleCount: chunk.count)
        let qCrossKV = Self.buildQuantizedCrossKV(
            encoderOutput: encCompacted,
            layers: decoder.layers,
            mask1536: crossMask1536
        )
        return try decodeSingleWindow(qCrossKV: qCrossKV, languageToken: languageToken)
    }

    /// Compacts post-encoder 1500-frame output for short/medium single chunks by keeping all
    /// speech frames plus post-speech margin (`>= 64` frames) and the trailing 64 attention-sink
    /// frames, aligned to a multiple of 64 for zero-padding quantized cross-KV attention.
    private static func compactEncoderOutput(_ enc: MLXArray, sampleCount: Int) -> MLXArray {
        let audioFrames = max(1, (sampleCount + 319) / 320)
        let tailFrames = 64
        let speechEnd = ((audioFrames + 64 + 63) / 64) * 64
        guard speechEnd + tailFrames <= 1344 else {
            return enc
        }
        return concatenated(
            [enc[0..., 0..<speechEnd, 0...], enc[0..., (encoderFrames - tailFrames)..<encoderFrames, 0...]],
            axis: 1
        )
    }

    // MARK: - Mel Spectrogram & Hybrid AudioEncoder

    private func computeLogMelSingle(chunk: [Float]) -> MLXArray {
        let pad = 200
        let paddedLen = Self.windowSamples + 2 * pad
        var flat = [Float](repeating: 0, count: paddedLen)

        let copyCount = min(chunk.count, Self.windowSamples)
        if copyCount > 0 {
            chunk.withUnsafeBufferPointer { src in
                flat.withUnsafeMutableBufferPointer { dst in
                    dst.baseAddress!.advanced(by: pad).update(from: src.baseAddress!, count: copyCount)
                }
            }
        }
        for i in 0..<pad {
            flat[pad - 1 - i] = flat[pad + 1 + i]
            flat[pad + Self.windowSamples + i] = flat[pad + Self.windowSamples - 2 - i]
        }

        let audio = MLXArray(flat, [1, paddedLen, 1]).asType(.float16)
        let re = conv1d(audio, mel.convReal, stride: 160)
        let im = conv1d(audio, mel.convImag, stride: 160)
        let mag = (re * re + im * im)[0..., 0..<3000, 0...]
        let melSpec = matmul(mag, mel.melFiltersT).asType(.float32)

        let logSpec = log(maximum(melSpec, MLXArray(Float(1e-10)))) * Float(0.4342944819)
        let maxPerItem = logSpec.max(axes: [1, 2], keepDims: true)
        let clamped = maximum(logSpec, maxPerItem - Float(8.0))
        return ((clamped + Float(4.0)) * Float(0.25)).asType(.float16).transposed(0, 2, 1)
    }

    private func computeLogMelBatch(chunks: [[Float]]) -> MLXArray {
        let batch = chunks.count
        let pad = 200
        let paddedLen = Self.windowSamples + 2 * pad
        var flat = [Float](repeating: 0, count: batch * paddedLen)

        for (b, chunk) in chunks.enumerated() {
            let base = b * paddedLen
            let copyCount = min(chunk.count, Self.windowSamples)
            if copyCount > 0 {
                chunk.withUnsafeBufferPointer { src in
                    flat.withUnsafeMutableBufferPointer { dst in
                        dst.baseAddress!.advanced(by: base + pad).update(from: src.baseAddress!, count: copyCount)
                    }
                }
            }
            for i in 0..<pad {
                flat[base + pad - 1 - i] = flat[base + pad + 1 + i]
                flat[base + pad + Self.windowSamples + i] = flat[base + pad + Self.windowSamples - 2 - i]
            }
        }

        let audio = MLXArray(flat, [batch, paddedLen, 1]).asType(.float16)
        let re = conv1d(audio, mel.convReal, stride: 160)
        let im = conv1d(audio, mel.convImag, stride: 160)
        let mag = (re * re + im * im)[0..., 0..<3000, 0...]
        let melSpec = matmul(mag, mel.melFiltersT).asType(.float32)

        let logSpec = log(maximum(melSpec, MLXArray(Float(1e-10)))) * Float(0.4342944819)
        let maxPerItem = logSpec.max(axes: [1, 2], keepDims: true)
        let clamped = maximum(logSpec, maxPerItem - Float(8.0))
        return ((clamped + Float(4.0)) * Float(0.25)).asType(.float16).transposed(0, 2, 1)
    }

    private static func runMLXEncoder(
        melNCHW: MLXArray,
        encoder: WhisperCoreMLWeightLoader.EncoderWeights
    ) -> MLXArray {
        let batch = melNCHW.dim(0)
        var x = conv1d(melNCHW.transposed(0, 2, 1), encoder.conv1Weight, stride: 1, padding: 1) + encoder.conv1Bias
        x = compiledGelu(x)
        x = conv1d(x, encoder.conv2Weight, stride: 2, padding: 1) + encoder.conv2Bias
        x = compiledGelu(x)
        let frames = x.dim(1)
        x = x + encoder.posEmbed[0..<frames, 0...]

        for layer in encoder.layers {
            let h = MLXFast.layerNorm(x, weight: layer.selfAttnLN.weight, bias: layer.selfAttnLN.bias, eps: 1e-5)
            let qkv = layer.qkv(h)
            let parts = split(qkv, parts: 3, axis: -1)
            let q = parts[0].reshaped([batch, frames, Self.numHeads, Self.headDim]).transposed(0, 2, 1, 3)
            let k = parts[1].reshaped([batch, frames, Self.numHeads, Self.headDim]).transposed(0, 2, 1, 3)
            let v = parts[2].reshaped([batch, frames, Self.numHeads, Self.headDim]).transposed(0, 2, 1, 3)
            let attn = MLXFast.scaledDotProductAttention(queries: q, keys: k, values: v, scale: Self.attnScale, mask: .none)
            x = x + layer.oProj(attn.transposed(0, 2, 1, 3).reshaped([batch, frames, 1280]))

            let hFfn = MLXFast.layerNorm(x, weight: layer.finalLN.weight, bias: layer.finalLN.bias, eps: 1e-5)
            x = x + layer.fc2(compiledGelu(layer.fc1(hFfn)))
        }
        return MLXFast.layerNorm(x, weight: encoder.lnPost.weight, bias: encoder.lnPost.bias, eps: 1e-5)
    }

    /// Encodes a batch of 2..8 30-second chunks concurrently across ANE (background thread)
    /// and MLX GPU (caller thread) via atomic work-stealing, overlapping `buildQuantizedCrossKV`
    /// for already-completed chunks while ANE finishes its final chunk.
    private func encodeAndBuildCrossKVParallel(chunks: [[Float]]) throws -> [QuantizedCrossKVLayer] {
        let count = chunks.count
        let mels = computeLogMelBatch(chunks: chunks)
        let melHosts = extractMelFP16Host(mels)

        let lock = NSLock()
        nonisolated(unsafe) var nextIndex = 0
        nonisolated(unsafe) var aneResults = Array<[UInt16]?>(repeating: nil, count: count)
        nonisolated(unsafe) var aneError: Error?

        func claimNext() -> Int? {
            lock.lock()
            defer { lock.unlock() }
            guard nextIndex < count, aneError == nil else { return nil }
            let idx = nextIndex
            nextIndex += 1
            return idx
        }

        // ANE worker runs pure CoreML on a background thread (never touches MLX).
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            while let idx = claimNext() {
                do {
                    let encoded = try self.encodeSingleOnANE(melFP16: melHosts[idx])
                    lock.lock()
                    aneResults[idx] = encoded
                    lock.unlock()
                } catch {
                    lock.lock()
                    aneError = error
                    lock.unlock()
                    break
                }
            }
            group.leave()
        }

        // Caller thread runs MLX GPU encoder in parallel with ANE.
        var gpuResults = Array<MLXArray?>(repeating: nil, count: count)
        while let idx = claimNext() {
            let melSlice = mels[idx..<(idx + 1), 0..., 0...]
            let encOut = Self.runMLXEncoder(melNCHW: melSlice, encoder: mlxEncoder)
            eval(encOut)
            gpuResults[idx] = encOut
        }

        // Snapshot chunks already completed by GPU or ANE so GPU can compute their cross-KV
        // during ANE's final chunk instead of sitting idle on group.wait().
        var readyIndices: [Int] = []
        var readyEncs: [MLXArray] = []
        lock.lock()
        let aneSnap = aneResults
        lock.unlock()
        for i in 0..<count {
            if let gpu = gpuResults[i] {
                readyIndices.append(i)
                readyEncs.append(gpu)
            } else if let host = aneSnap[i] {
                let arr = host.withUnsafeBytes { raw in
                    MLXArray(raw, [1, 1280, Self.encoderFrames], type: UInt16.self).view(dtype: .float16).transposed(0, 2, 1)
                }
                readyIndices.append(i)
                readyEncs.append(arr)
            }
        }

        if readyIndices.count == count {
            group.wait()
            if let aneError { throw aneError }
            let encBatch = concatenated(readyEncs, axis: 0)
            return Self.buildQuantizedCrossKV(encoderOutput: encBatch, layers: decoder.layers, mask1536: crossMask1536)
        }

        // Compute quantized cross-KV for already-ready chunks while ANE finishes the remaining chunk(s).
        var readyQCKV: [QuantizedCrossKVLayer]?
        if !readyEncs.isEmpty {
            let partialEnc = concatenated(readyEncs, axis: 0)
            let q = Self.buildQuantizedCrossKV(encoderOutput: partialEnc, layers: decoder.layers, mask1536: crossMask1536)
            var toEval: [MLXArray] = []
            toEval.reserveCapacity(q.count * 6)
            for layer in q {
                toEval.append(layer.kW); toEval.append(layer.kS)
                if let kb = layer.kB { toEval.append(kb) }
                toEval.append(layer.vW); toEval.append(layer.vS)
                if let vb = layer.vB { toEval.append(vb) }
            }
            eval(toEval)
            readyQCKV = q
        }

        group.wait()
        if let aneError {
            throw aneError
        }

        let readySet = Set(readyIndices)
        var tailIndices: [Int] = []
        var tailEncs: [MLXArray] = []
        for i in 0..<count where !readySet.contains(i) {
            if let host = aneResults[i] {
                let arr = host.withUnsafeBytes { raw in
                    MLXArray(raw, [1, 1280, Self.encoderFrames], type: UInt16.self).view(dtype: .float16).transposed(0, 2, 1)
                }
                tailIndices.append(i)
                tailEncs.append(arr)
            }
        }

        guard let readyQCKV else {
            let encBatch = concatenated(tailEncs, axis: 0)
            return Self.buildQuantizedCrossKV(encoderOutput: encBatch, layers: decoder.layers, mask1536: crossMask1536)
        }
        guard !tailEncs.isEmpty else {
            return readyQCKV
        }

        let tailQCKV = Self.buildQuantizedCrossKV(
            encoderOutput: concatenated(tailEncs, axis: 0),
            layers: decoder.layers,
            mask1536: crossMask1536
        )

        // Merge ready + tail quantized cross-KV in original chunk order 0..<count.
        var orderMap = Array(repeating: Int32(0), count: count)
        for (pos, origIdx) in readyIndices.enumerated() {
            orderMap[origIdx] = Int32(pos)
        }
        for (pos, origIdx) in tailIndices.enumerated() {
            orderMap[origIdx] = Int32(readyIndices.count + pos)
        }
        let reorderIdx = MLXArray(orderMap)

        var merged: [QuantizedCrossKVLayer] = []
        merged.reserveCapacity(readyQCKV.count)
        for i in 0..<readyQCKV.count {
            let a = readyQCKV[i]
            let b = tailQCKV[i]
            merged.append(QuantizedCrossKVLayer(
                kW: take(concatenated([a.kW, b.kW], axis: 0), reorderIdx, axis: 0),
                kS: take(concatenated([a.kS, b.kS], axis: 0), reorderIdx, axis: 0),
                kB: (a.kB != nil && b.kB != nil) ? take(concatenated([a.kB!, b.kB!], axis: 0), reorderIdx, axis: 0) : nil,
                vW: take(concatenated([a.vW, b.vW], axis: 0), reorderIdx, axis: 0),
                vS: take(concatenated([a.vS, b.vS], axis: 0), reorderIdx, axis: 0),
                vB: (a.vB != nil && b.vB != nil) ? take(concatenated([a.vB!, b.vB!], axis: 0), reorderIdx, axis: 0) : nil,
                scoreMask: a.scoreMask
            ))
        }
        return merged
    }

    private func encodeSingleChunkOnANE(melNCHW: MLXArray) throws -> MLXArray {
        eval(melNCHW)
        let raw = melNCHW.asData(access: .noCopyIfContiguous).data
        encoderInputBuffer.withUnsafeMutableBytes { dst, strides in
            raw.withUnsafeBytes { src in
                let srcPtr = src.baseAddress!.assumingMemoryBound(to: UInt16.self)
                let dstPtr = dst.baseAddress!.assumingMemoryBound(to: UInt16.self)
                let dstRowStride = strides[1]
                if dstRowStride == 3000 {
                    dstPtr.update(from: srcPtr, count: 128 * 3000)
                } else {
                    for r in 0..<128 {
                        dstPtr.advanced(by: r * dstRowStride).update(from: srcPtr.advanced(by: r * 3000), count: 3000)
                    }
                }
            }
        }

        let provider = try MLDictionaryFeatureProvider(dictionary: ["melspectrogram_features": encoderInputBuffer])
        let out = try coreMLEncoder.prediction(from: provider, options: encoderPredictionOptions)
        let outArr = out.featureValue(for: "encoder_output_embeds")?.multiArrayValue ?? encoderOutputBacking

        return outArr.withUnsafeBytes { src in
            let srcPtr = src.baseAddress!.assumingMemoryBound(to: UInt16.self)
            let rowStride = outArr.strides[1].intValue
            if rowStride == Self.encoderFrames {
                return MLXArray(
                    UnsafeRawBufferPointer(start: srcPtr, count: 1280 * Self.encoderFrames * 2),
                    [1, 1280, Self.encoderFrames],
                    type: UInt16.self
                ).view(dtype: .float16).transposed(0, 2, 1)
            }
            var host = [UInt16](repeating: 0, count: 1280 * Self.encoderFrames)
            host.withUnsafeMutableBufferPointer { dst in
                for r in 0..<1280 {
                    dst.baseAddress!.advanced(by: r * Self.encoderFrames)
                        .update(from: srcPtr.advanced(by: r * rowStride), count: Self.encoderFrames)
                }
            }
            return host.withUnsafeBytes { rawBuf in
                MLXArray(rawBuf, [1, 1280, Self.encoderFrames], type: UInt16.self).view(dtype: .float16).transposed(0, 2, 1)
            }
        }
    }

    private func extractMelFP16Host(_ melNCHW: MLXArray) -> [[UInt16]] {
        eval(melNCHW)
        let batch = melNCHW.dim(0)
        let raw = melNCHW.asData(access: .noCopyIfContiguous).data
        let elemPerChunk = 128 * 3000
        var chunks: [[UInt16]] = []
        chunks.reserveCapacity(batch)
        raw.withUnsafeBytes { ptr in
            let base = ptr.baseAddress!.assumingMemoryBound(to: UInt16.self)
            for b in 0..<batch {
                chunks.append(Array(UnsafeBufferPointer(start: base.advanced(by: b * elemPerChunk), count: elemPerChunk)))
            }
        }
        return chunks
    }

    private func encodeSingleOnANE(melFP16: [UInt16]) throws -> [UInt16] {
        encoderInputBuffer.withUnsafeMutableBytes { dst, strides in
            melFP16.withUnsafeBufferPointer { src in
                let srcPtr = src.baseAddress!
                let dstPtr = dst.baseAddress!.assumingMemoryBound(to: UInt16.self)
                let dstRowStride = strides[1]
                if dstRowStride == 3000 {
                    dstPtr.update(from: srcPtr, count: 128 * 3000)
                } else {
                    for r in 0..<128 {
                        dstPtr.advanced(by: r * dstRowStride).update(from: srcPtr.advanced(by: r * 3000), count: 3000)
                    }
                }
            }
        }

        let provider = try MLDictionaryFeatureProvider(dictionary: ["melspectrogram_features": encoderInputBuffer])
        let out = try coreMLEncoder.prediction(from: provider, options: encoderPredictionOptions)
        let outArr = out.featureValue(for: "encoder_output_embeds")?.multiArrayValue ?? encoderOutputBacking

        var host = [UInt16](repeating: 0, count: 1280 * Self.encoderFrames)
        outArr.withUnsafeBytes { src in
            let srcPtr = src.baseAddress!.assumingMemoryBound(to: UInt16.self)
            let rowStride = outArr.strides[1].intValue
            host.withUnsafeMutableBufferPointer { dst in
                if rowStride == Self.encoderFrames {
                    dst.baseAddress!.update(from: srcPtr, count: 1280 * Self.encoderFrames)
                } else {
                    for r in 0..<1280 {
                        dst.baseAddress!.advanced(by: r * Self.encoderFrames)
                            .update(from: srcPtr.advanced(by: r * rowStride), count: Self.encoderFrames)
                    }
                }
            }
        }
        return host
    }

    private static func makeIOSurfaceFP16Array(shape: [Int]) throws -> MLMultiArray {
        let width = shape.last ?? 1
        let height = shape.dropLast().reduce(1, *)
        var pixelBuffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_OneComponent16Half,
            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary,
            &pixelBuffer
        )
        if status == kCVReturnSuccess, let pb = pixelBuffer {
            let arr = MLMultiArray(pixelBuffer: pb, shape: shape.map(NSNumber.init))
            arr.withUnsafeMutableBytes { buf, _ in
                memset(buf.baseAddress!, 0, buf.count)
            }
            return arr
        }
        return try MLMultiArray(shape: shape.map(NSNumber.init), dataType: .float16)
    }

    // MARK: - Self-Attention & Quantized Cross-Attention KV Caches

    /// Quantized cross-attention KV cache (`bits = 4`, `groupSize = 64`), pre-padded to a multiple
    /// of 64 frames so decoding needs zero `padded()` ops and runs 6.2x faster than FP16 SDPA at
    /// `B=4` (2.23ms vs 13.82ms) and 1.5x faster at `B=1` (1.07ms vs 1.63ms).
    private struct QuantizedCrossKVLayer {
        var kW: MLXArray
        var kS: MLXArray
        var kB: MLXArray?
        var vW: MLXArray
        var vS: MLXArray
        var vB: MLXArray?
        let scoreMask: MLXArray? // nil when frames % 64 == 0

        mutating func compact(keepIndices: MLXArray) {
            kW = take(kW, keepIndices, axis: 0)
            kS = take(kS, keepIndices, axis: 0)
            if let kb = kB { kB = take(kb, keepIndices, axis: 0) }
            vW = take(vW, keepIndices, axis: 0)
            vS = take(vS, keepIndices, axis: 0)
            if let vb = vB { vB = take(vb, keepIndices, axis: 0) }
        }

        func slice(batchIndex b: Int) -> QuantizedCrossKVLayer {
            QuantizedCrossKVLayer(
                kW: kW[b..<(b + 1), 0..., 0..., 0...],
                kS: kS[b..<(b + 1), 0..., 0..., 0...],
                kB: kB.map { $0[b..<(b + 1), 0..., 0..., 0...] },
                vW: vW[b..<(b + 1), 0..., 0..., 0...],
                vS: vS[b..<(b + 1), 0..., 0..., 0...],
                vB: vB.map { $0[b..<(b + 1), 0..., 0..., 0...] },
                scoreMask: scoreMask
            )
        }
    }

    /// Pre-allocated step-grown self-attention KV cache (grows in 64-token blocks to avoid
    /// per-token `concatenated` copies across all 32 layers).
    private final class SelfAttentionCache {
        private static let step = 64
        private let layerCount: Int
        private var keys: [MLXArray] = []
        private var values: [MLXArray] = []
        private(set) var offset: Int = 0
        private var capacity: Int = 0
        private var batch: Int = 0

        init(layerCount: Int) {
            self.layerCount = layerCount
        }

        func update(layer: Int, kNew: MLXArray, vNew: MLXArray) -> (k: MLXArray, v: MLXArray) {
            let b = kNew.dim(0)
            let seqLen = kNew.dim(2)
            if layer == 0 {
                let needed = offset + seqLen
                if keys.isEmpty {
                    batch = b
                    capacity = ((needed + Self.step - 1) / Self.step) * Self.step
                    keys = (0..<layerCount).map { _ in MLXArray.zeros([b, WhisperMLXEngine.numHeads, capacity, WhisperMLXEngine.headDim], dtype: .float16) }
                    values = (0..<layerCount).map { _ in MLXArray.zeros([b, WhisperMLXEngine.numHeads, capacity, WhisperMLXEngine.headDim], dtype: .float16) }
                } else if needed > capacity {
                    let extra = ((needed - capacity + Self.step - 1) / Self.step) * Self.step
                    let z = MLXArray.zeros([batch, WhisperMLXEngine.numHeads, extra, WhisperMLXEngine.headDim], dtype: .float16)
                    for i in 0..<layerCount {
                        keys[i] = concatenated([keys[i], z], axis: 2)
                        values[i] = concatenated([values[i], z], axis: 2)
                    }
                    capacity += extra
                }
            }
            let prev = offset
            let next = prev + seqLen
            keys[layer][0..., 0..., prev..<next, 0...] = kNew
            values[layer][0..., 0..., prev..<next, 0...] = vNew
            if layer == layerCount - 1 {
                offset = next
            }
            return (keys[layer][0..., 0..., 0..<next, 0...], values[layer][0..., 0..., 0..<next, 0...])
        }

        func compact(keepIndices: MLXArray) {
            for i in 0..<keys.count {
                keys[i] = take(keys[i], keepIndices, axis: 0)
                values[i] = take(values[i], keepIndices, axis: 0)
            }
            batch = keepIndices.dim(0)
        }
    }

    private static func buildQuantizedCrossKV(
        encoderOutput: MLXArray,
        layers: [WhisperCoreMLWeightLoader.DecoderLayerWeights],
        mask1536: MLXArray,
        forceMask: MLXArray? = nil
    ) -> [QuantizedCrossKVLayer] {
        let batch = encoderOutput.dim(0)
        let frames = encoderOutput.dim(1)
        let padFrames = (Self.crossKVGroupSize - (frames % Self.crossKVGroupSize)) % Self.crossKVGroupSize
        let scoreMask: MLXArray?
        if let forceMask {
            scoreMask = forceMask
        } else if padFrames == 0 {
            scoreMask = nil
        } else if frames == Self.encoderFrames {
            scoreMask = mask1536
        } else {
            var host = [Float](repeating: 0, count: frames + padFrames)
            for j in frames..<(frames + padFrames) { host[j] = -1e9 }
            scoreMask = MLXArray(host)
        }

        var result: [QuantizedCrossKVLayer] = []
        result.reserveCapacity(layers.count)
        for layer in layers {
            let kv = layer.crossKV(encoderOutput)
            let parts = split(kv, parts: 2, axis: -1)
            var k = parts[0].reshaped([batch, frames, Self.numHeads, Self.headDim]).transposed(0, 2, 1, 3)
            var vT = parts[1].reshaped([batch, frames, Self.numHeads, Self.headDim]).transposed(0, 2, 3, 1)
            if padFrames > 0 {
                k = padded(k, widths: [.init(0), .init(0), .init((0, padFrames)), .init(0)])
                vT = padded(vT, widths: [.init(0), .init(0), .init(0), .init((0, padFrames))])
            }
            let (kW, kS, kB) = quantized(k, groupSize: Self.crossKVGroupSize, bits: Self.crossKVBits)
            let (vW, vS, vB) = quantized(vT, groupSize: Self.crossKVGroupSize, bits: Self.crossKVBits)
            result.append(QuantizedCrossKVLayer(
                kW: kW, kS: kS, kB: kB,
                vW: vW, vS: vS, vB: vB,
                scoreMask: scoreMask
            ))
        }
        return result
    }

    // MARK: - Text Decoder Forward Step

    private static func runDecoderStep(
        tokens: MLXArray,
        cache: SelfAttentionCache,
        qCrossKV: [QuantizedCrossKVLayer],
        decoder: WhisperCoreMLWeightLoader.DecoderWeights
    ) -> MLXArray {
        let batch = tokens.dim(0)
        let seqLen = tokens.dim(1)
        let posOffset = cache.offset
        let posSlice = decoder.embedPositions[posOffset..<(posOffset + seqLen), 0...]
        var x = decoder.embedTokens[tokens] + posSlice
        let maskMode: MLXFast.ScaledDotProductAttentionMaskMode = seqLen > 1 ? .causal : .none

        for i in 0..<decoder.layers.count {
            let layer = decoder.layers[i]
            let h = MLXFast.layerNorm(x, weight: layer.selfAttnLN.weight, bias: layer.selfAttnLN.bias, eps: 1e-5)
            let qkv = layer.selfQKV(h)
            let parts = split(qkv, parts: 3, axis: -1)
            let q = parts[0].reshaped([batch, seqLen, Self.numHeads, Self.headDim]).transposed(0, 2, 1, 3)
            let kNew = parts[1].reshaped([batch, seqLen, Self.numHeads, Self.headDim]).transposed(0, 2, 1, 3)
            let vNew = parts[2].reshaped([batch, seqLen, Self.numHeads, Self.headDim]).transposed(0, 2, 1, 3)

            let (kFull, vFull) = cache.update(layer: i, kNew: kNew, vNew: vNew)
            let selfAttn = MLXFast.scaledDotProductAttention(
                queries: q, keys: kFull, values: vFull, scale: Self.attnScale, mask: maskMode
            )
            let selfOut = selfAttn.transposed(0, 2, 1, 3).reshaped([batch, seqLen, 1280])
            x = x + layer.selfOProj(selfOut)

            let hCross = MLXFast.layerNorm(x, weight: layer.crossAttnLN.weight, bias: layer.crossAttnLN.bias, eps: 1e-5)
            let cq = layer.crossQProj(hCross).reshaped([batch, seqLen, Self.numHeads, Self.headDim]).transposed(0, 2, 1, 3)
            let qkvLayer = qCrossKV[i]
            let scores = quantizedMM(
                cq, qkvLayer.kW, scales: qkvLayer.kS, biases: qkvLayer.kB,
                transpose: true, groupSize: Self.crossKVGroupSize, bits: Self.crossKVBits
            )
            let probs: MLXArray
            if let scoreMask = qkvLayer.scoreMask {
                probs = Self.compiledMaskedSoftmax([scores, scoreMask])[0]
            } else {
                probs = Self.compiledSoftmax(scores)
            }
            let crossAttn = quantizedMM(
                probs, qkvLayer.vW, scales: qkvLayer.vS, biases: qkvLayer.vB,
                transpose: true, groupSize: Self.crossKVGroupSize, bits: Self.crossKVBits
            )
            let crossOut = crossAttn.transposed(0, 2, 1, 3).reshaped([batch, seqLen, 1280])
            x = x + layer.crossOProj(crossOut)

            let hFfn = MLXFast.layerNorm(x, weight: layer.finalLN.weight, bias: layer.finalLN.bias, eps: 1e-5)
            x = x + layer.fc2(Self.compiledGelu(layer.fc1(hFfn)))
        }

        let lastHidden = seqLen == 1 ? x.squeezed(axis: 1) : x[0..., seqLen - 1, 0...]
        let normed = MLXFast.layerNorm(lastHidden, weight: decoder.lnPost.weight, bias: decoder.lnPost.bias, eps: 1e-5)
        return decoder.lmHead(normed)
    }

    // MARK: - Decoding

    private struct WindowOutcome {
        let tokens: [Int]
        let avgLogProb: Float
        let noSpeechProb: Float
        let compressionRatio: Float
        let hitRepetitionLoop: Bool

        var isSilence: Bool {
            noSpeechProb > 0.85 && avgLogProb < -1.0
        }

        func needsFallback(config: DecodeConfig) -> Bool {
            if noSpeechProb > config.noSpeechThreshold && avgLogProb < config.logProbThreshold {
                return false
            }
            if hitRepetitionLoop { return true }
            if compressionRatio > config.compressionRatioThreshold { return true }
            if avgLogProb < config.logProbThreshold { return true }
            return false
        }
    }

    private func decodeSingleWindow(
        qCrossKV: [QuantizedCrossKVLayer],
        languageToken: Int?
    ) throws -> (text: String, detectedLanguageToken: Int) {
        let cache = SelfAttentionCache(layerCount: decoder.layers.count)
        var deferredLangArr: MLXArray?
        var deferredNoSpeechArr: MLXArray?

        // Chain SOT -> [detectedLang, transcribe, noTimestamps] directly on GPU with ZERO sync stall.
        let tsToken = decodeConfig.withoutTimestamps
            ? WhisperTokenizerFast.noTimestampsToken
            : WhisperTokenizerFast.timestampBeginToken
        let prefillArray: MLXArray

        if let languageToken {
            prefillArray = MLXArray([
                Int32(WhisperTokenizerFast.sotToken),
                Int32(languageToken),
                Int32(WhisperTokenizerFast.transcribeToken),
                Int32(tsToken),
            ], [1, 4])
        } else {
            let sot = MLXArray([Int32(WhisperTokenizerFast.sotToken)], [1, 1])
            let sotLogits = Self.runDecoderStep(
                tokens: sot, cache: cache, qCrossKV: qCrossKV, decoder: decoder
            )
            let sotF32 = sotLogits[0].asType(.float32)
            let langTokenArr = (argMax(sotF32[WhisperTokenizerFast.firstLanguageToken...WhisperTokenizerFast.lastLanguageToken]).asType(.int32) + Int32(WhisperTokenizerFast.firstLanguageToken)).reshaped([1, 1])
            let restArr = MLXArray([Int32(WhisperTokenizerFast.transcribeToken), Int32(tsToken)], [1, 2])
            prefillArray = concatenated([langTokenArr, restArr], axis: 1)
            deferredLangArr = langTokenArr
            deferredNoSpeechArr = exp(sotF32[WhisperTokenizerFast.noSpeechToken] - logSumExp(sotF32))
        }

        let (greedy, resolvedLang) = try runSingleDecode(
            qCrossKV: qCrossKV,
            prefillArray: prefillArray,
            cache: cache,
            fixedLanguageToken: languageToken,
            deferredLangArr: deferredLangArr,
            deferredNoSpeechArr: deferredNoSpeechArr,
            temperature: 0
        )

        var best = greedy
        if best.needsFallback(config: decodeConfig) {
            let fallbackPrefill = MLXArray([
                Int32(WhisperTokenizerFast.sotToken),
                Int32(resolvedLang),
                Int32(WhisperTokenizerFast.transcribeToken),
                Int32(tsToken),
            ], [1, 4])
            for temp in decodeConfig.fallbackTemperatures {
                try Task.checkCancellation()
                let freshCache = SelfAttentionCache(layerCount: decoder.layers.count)
                let (candidate, _) = try runSingleDecode(
                    qCrossKV: qCrossKV,
                    prefillArray: fallbackPrefill,
                    cache: freshCache,
                    fixedLanguageToken: resolvedLang,
                    deferredLangArr: nil,
                    deferredNoSpeechArr: nil,
                    temperature: temp,
                    knownNoSpeechProb: best.noSpeechProb
                )
                best = candidate
                if !candidate.needsFallback(config: decodeConfig) {
                    break
                }
            }
        }

        let text = best.isSilence ? "" : tokenizer.decode(tokens: best.tokens).trimmingCharacters(in: .whitespacesAndNewlines)
        return (text, resolvedLang)
    }

    private func runSingleDecode(
        qCrossKV: [QuantizedCrossKVLayer],
        prefillArray: MLXArray,
        cache: SelfAttentionCache,
        fixedLanguageToken: Int?,
        deferredLangArr: MLXArray?,
        deferredNoSpeechArr: MLXArray?,
        temperature: Float,
        knownNoSpeechProb: Float = 0
    ) throws -> (outcome: WindowOutcome, resolvedLanguageToken: Int) {
        let prefillLogits = Self.runDecoderStep(
            tokens: prefillArray, cache: cache, qCrossKV: qCrossKV, decoder: decoder
        )
        let maxNewTokens = min(decodeConfig.maxTokensPerWindow, 444) - cache.offset

        var generated: [Int] = []
        generated.reserveCapacity(128)
        var sumLogProb: Float = 0
        var hitRepetitionLoop = false

        let beginMask = decodeConfig.withoutTimestamps ? beginSuppressMaskNoTimestamps : beginSuppressMaskWithTimestamps
        let baseMask = decodeConfig.withoutTimestamps ? baseSuppressMaskNoTimestamps : baseSuppressMaskWithTimestamps

        var (pendingToken, pendingLogProb) = sampleToken(
            logits: prefillLogits, mask: beginMask, temperature: temperature
        )
        if let deferredLangArr, let deferredNoSpeechArr {
            asyncEval(pendingToken, pendingLogProb, deferredLangArr, deferredNoSpeechArr)
        } else {
            asyncEval(pendingToken, pendingLogProb)
        }

        for step in 0..<maxNewTokens {
            try Task.checkCancellation()
            let token = Int(pendingToken.item(Int32.self))
            let lp = pendingLogProb.item(Float.self)

            if token == WhisperTokenizerFast.eotToken {
                break
            }

            generated.append(token)
            sumLogProb += lp

            if generated.count >= 24 && Self.hasRepetitionLoop(generated) {
                hitRepetitionLoop = true
                break
            }

            if step + 1 >= maxNewTokens {
                break
            }

            let nextInput = MLXArray([Int32(token)], [1, 1])
            let logits = Self.runDecoderStep(
                tokens: nextInput, cache: cache, qCrossKV: qCrossKV, decoder: decoder
            )
            let sampled = sampleToken(logits: logits, mask: baseMask, temperature: temperature)
            pendingToken = sampled.token
            pendingLogProb = sampled.logProb
            asyncEval(pendingToken, pendingLogProb)
        }

        let resolvedLang = fixedLanguageToken ?? Int(deferredLangArr?.item(Int32.self) ?? Int32(WhisperTokenizerFast.firstLanguageToken))
        let noSpeechProb = deferredNoSpeechArr?.item(Float.self) ?? knownNoSpeechProb
        let avgLogProb = generated.isEmpty ? 0 : sumLogProb / Float(generated.count)
        let wordTokens = generated.filter { $0 < WhisperTokenizerFast.eotToken }
        let ratio = Self.compressionRatio(of: wordTokens)
        return (
            WindowOutcome(
                tokens: wordTokens,
                avgLogProb: avgLogProb,
                noSpeechProb: noSpeechProb,
                compressionRatio: ratio,
                hitRepetitionLoop: hitRepetitionLoop
            ),
            resolvedLang
        )
    }

    private func decodeBatchWindows(
        batchCount: Int,
        qCrossKV: [QuantizedCrossKVLayer],
        languageToken: Int?
    ) throws -> (texts: [String], detectedLanguageToken: Int) {
        var activeQCrossKV = qCrossKV
        let cache = SelfAttentionCache(layerCount: decoder.layers.count)

        let tsToken = decodeConfig.withoutTimestamps
            ? WhisperTokenizerFast.noTimestampsToken
            : WhisperTokenizerFast.timestampBeginToken

        // Run batched SOT [B, 1] first to compute per-chunk noSpeechProb (and detect language on chunk 0
        // if needed) in one pass, then chain [lang, transcribe, ts] directly into the same KV cache.
        let sotBatch = MLXArray([Int32](repeating: Int32(WhisperTokenizerFast.sotToken), count: batchCount), [batchCount, 1])
        let sotLogits = Self.runDecoderStep(
            tokens: sotBatch, cache: cache, qCrossKV: activeQCrossKV, decoder: decoder
        )
        let sotF32 = sotLogits.asType(.float32)
        let noSpeechProbsArr = exp(sotF32[0..., WhisperTokenizerFast.noSpeechToken] - logSumExp(sotF32, axis: -1))

        let resolvedLang: Int
        if let languageToken {
            resolvedLang = languageToken
        } else {
            let langLogits = sotF32[0, WhisperTokenizerFast.firstLanguageToken...WhisperTokenizerFast.lastLanguageToken]
            let langTokArr = argMax(langLogits).asType(.int32) + Int32(WhisperTokenizerFast.firstLanguageToken)
            resolvedLang = Int(langTokArr.item(Int32.self))
        }

        let restRow: [Int32] = [Int32(resolvedLang), Int32(WhisperTokenizerFast.transcribeToken), Int32(tsToken)]
        var restFlat = [Int32]()
        restFlat.reserveCapacity(batchCount * 3)
        for _ in 0..<batchCount { restFlat.append(contentsOf: restRow) }
        let prefillRest = MLXArray(restFlat, [batchCount, 3])

        let promptRow: [Int32] = [
            Int32(WhisperTokenizerFast.sotToken),
            Int32(resolvedLang),
            Int32(WhisperTokenizerFast.transcribeToken),
            Int32(tsToken),
        ]

        let prefillLogits = Self.runDecoderStep(
            tokens: prefillRest, cache: cache, qCrossKV: activeQCrossKV, decoder: decoder
        )
        let maxNewTokens = min(decodeConfig.maxTokensPerWindow, 444) - cache.offset

        let beginMask = decodeConfig.withoutTimestamps ? beginSuppressMaskNoTimestamps : beginSuppressMaskWithTimestamps
        let baseMask = decodeConfig.withoutTimestamps ? baseSuppressMaskNoTimestamps : baseSuppressMaskWithTimestamps

        var generated = Array(repeating: [Int](), count: batchCount)
        var sumLogProbs = Array(repeating: Float(0), count: batchCount)
        var hitLoop = Array(repeating: false, count: batchCount)
        var activeOrigIndices = Array(0..<batchCount)

        let firstSample = Self.compiledGreedySample([prefillLogits, beginMask])
        var pendingTokens = firstSample[0]
        var pendingLogProbs = firstSample[1]
        asyncEval(pendingTokens, pendingLogProbs, noSpeechProbsArr)

        for step in 0..<maxNewTokens {
            try Task.checkCancellation()
            let tokensCPU = pendingTokens.asArray(Int32.self)
            let logProbsCPU = pendingLogProbs.asArray(Float.self)

            var keptSlots: [Int32] = []
            var keptOrigIndices: [Int] = []
            var nextInputs: [Int32] = []
            keptSlots.reserveCapacity(activeOrigIndices.count)
            keptOrigIndices.reserveCapacity(activeOrigIndices.count)
            nextInputs.reserveCapacity(activeOrigIndices.count)

            for (slot, origIdx) in activeOrigIndices.enumerated() {
                let tok = Int(tokensCPU[slot])
                if tok == WhisperTokenizerFast.eotToken {
                    continue
                }
                generated[origIdx].append(tok)
                sumLogProbs[origIdx] += logProbsCPU[slot]
                if generated[origIdx].count >= 24 && Self.hasRepetitionLoop(generated[origIdx]) {
                    hitLoop[origIdx] = true
                    continue
                }
                keptSlots.append(Int32(slot))
                keptOrigIndices.append(origIdx)
                nextInputs.append(Int32(tok))
            }

            if keptOrigIndices.isEmpty || step + 1 >= maxNewTokens {
                break
            }

            // Dynamic batch compaction: drop finished sequences from self-KV and quantized cross-KV.
            if keptSlots.count < activeOrigIndices.count {
                let keepIdx = MLXArray(keptSlots)
                cache.compact(keepIndices: keepIdx)
                for i in 0..<activeQCrossKV.count {
                    activeQCrossKV[i].compact(keepIndices: keepIdx)
                }
                activeOrigIndices = keptOrigIndices
            }

            let nextInputArray = MLXArray(nextInputs, [activeOrigIndices.count, 1])
            let logits = Self.runDecoderStep(
                tokens: nextInputArray, cache: cache, qCrossKV: activeQCrossKV, decoder: decoder
            )
            let sampled = Self.compiledGreedySample([logits, baseMask])
            pendingTokens = sampled[0]
            pendingLogProbs = sampled[1]
            asyncEval(pendingTokens, pendingLogProbs)
        }

        let noSpeechProbs = noSpeechProbsArr.asArray(Float.self)
        let fallbackPrefill = MLXArray(promptRow, [1, 4])
        var texts = [String]()
        texts.reserveCapacity(batchCount)
        for b in 0..<batchCount {
            let wordTokens = generated[b].filter { $0 < WhisperTokenizerFast.eotToken }
            let avgLP = generated[b].isEmpty ? 0 : sumLogProbs[b] / Float(generated[b].count)
            let ratio = Self.compressionRatio(of: wordTokens)
            var outcome = WindowOutcome(
                tokens: wordTokens,
                avgLogProb: avgLP,
                noSpeechProb: noSpeechProbs[b],
                compressionRatio: ratio,
                hitRepetitionLoop: hitLoop[b]
            )

            if outcome.needsFallback(config: decodeConfig) {
                let singleQCrossKV = qCrossKV.map { $0.slice(batchIndex: b) }
                for temp in decodeConfig.fallbackTemperatures {
                    try Task.checkCancellation()
                    let freshCache = SelfAttentionCache(layerCount: decoder.layers.count)
                    let (candidate, _) = try runSingleDecode(
                        qCrossKV: singleQCrossKV,
                        prefillArray: fallbackPrefill,
                        cache: freshCache,
                        fixedLanguageToken: resolvedLang,
                        deferredLangArr: nil,
                        deferredNoSpeechArr: nil,
                        temperature: temp,
                        knownNoSpeechProb: noSpeechProbs[b]
                    )
                    outcome = candidate
                    if !candidate.needsFallback(config: decodeConfig) {
                        break
                    }
                }
            }
            let text = outcome.isSilence ? "" : tokenizer.decode(tokens: outcome.tokens).trimmingCharacters(in: .whitespacesAndNewlines)
            texts.append(text)
        }

        return (texts, resolvedLang)
    }

    private func sampleToken(
        logits: MLXArray,
        mask: MLXArray,
        temperature: Float
    ) -> (token: MLXArray, logProb: MLXArray) {
        if temperature == 0 {
            let out = Self.compiledGreedySample([logits, mask])
            return (out[0][0], out[1][0])
        }
        let masked = logits[0].asType(.float32) + mask
        let lse = logSumExp(masked, axis: -1)
        let token = categorical(masked / temperature).asType(.int32)
        let chosenLogit = masked[token]
        return (token, chosenLogit - lse)
    }

    // MARK: - Audio Loading & Energy-Aware Chunking

    static func loadAudioSamples16kMono(from url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        let format = file.processingFormat
        if Int(format.sampleRate.rounded()) == sampleRate && format.channelCount == 1 {
            let totalFrames = Int(file.length)
            guard totalFrames > 0 else { return [] }
            guard let buffer = AVAudioPCMBuffer(
                pcmFormat: format,
                frameCapacity: AVAudioFrameCount(totalFrames)
            ) else {
                return try AudioConverter().resampleAudioFile(url)
            }
            try file.read(into: buffer)
            let count = Int(buffer.frameLength)
            guard count > 0, let channel = buffer.floatChannelData?[0] else { return [] }
            return Array(UnsafeBufferPointer(start: channel, count: count))
        }
        return try AudioConverter().resampleAudioFile(url)
    }

    /// Splits audio longer than 30 seconds at the quietest 200ms pause between 22s and 29.8s
    /// of each window so words are never cut across chunk boundaries.
    static func splitIntoChunks(samples: [Float]) -> [[Float]] {
        guard samples.count > windowSamples else {
            return [samples]
        }

        let frameSize = 800 // 50ms
        let frameCount = samples.count / frameSize
        var rms = [Float](repeating: 0, count: frameCount)
        samples.withUnsafeBufferPointer { ptr in
            guard let base = ptr.baseAddress else { return }
            for i in 0..<frameCount {
                var val: Float = 0
                vDSP_rmsqv(base.advanced(by: i * frameSize), 1, &val, vDSP_Length(frameSize))
                rms[i] = val
            }
        }

        var chunks: [[Float]] = []
        var start = 0
        let minRemainingSamples = sampleRate / 2
        let minChunkSamples = 22 * sampleRate

        while start < samples.count {
            let remaining = samples.count - start
            if remaining <= windowSamples {
                if remaining >= minRemainingSamples || chunks.isEmpty {
                    chunks.append(Array(samples[start..<samples.count]))
                }
                break
            }

            let searchStartFrame = (start + minChunkSamples) / frameSize
            let searchEndFrame = min(frameCount - 4, (start + windowSamples - 3_200) / frameSize)

            var bestFrame = min(frameCount, (start + windowSamples) / frameSize)
            if searchEndFrame > searchStartFrame {
                var bestEnergy = Float.greatestFiniteMagnitude
                for f in searchStartFrame...searchEndFrame {
                    let windowEnergy = rms[f] + rms[f + 1] + rms[f + 2] + rms[f + 3]
                    if windowEnergy < bestEnergy {
                        bestEnergy = windowEnergy
                        bestFrame = f + 2
                    }
                }
            }

            let splitSample = min(samples.count, max(start + minChunkSamples, bestFrame * frameSize))
            chunks.append(Array(samples[start..<splitSample]))
            start = splitSample
        }

        return chunks
    }

    // MARK: - Helpers

    private static func loadSuppressTokens(from modelDirectory: URL) -> (suppress: [Int], beginSuppress: [Int]) {
        let url = modelDirectory.appending(path: "generation_config.json")
        guard let data = try? Data(contentsOf: url),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return ([], [220, WhisperTokenizerFast.eotToken])
        }
        let suppress = json["suppress_tokens"] as? [Int] ?? []
        let beginSuppress = json["begin_suppress_tokens"] as? [Int] ?? [220, WhisperTokenizerFast.eotToken]
        return (suppress, beginSuppress)
    }

    /// Detects periodic repetition hallucinations (a 1..12 token n-gram repeating 4+ times consecutively).
    static func hasRepetitionLoop(_ tokens: [Int]) -> Bool {
        let n = tokens.count
        guard n >= 24 else { return false }
        let maxPeriod = min(12, n / 4)
        for period in 1...maxPeriod {
            var matches = true
            let checkLen = period * 3
            for i in 0..<checkLen {
                if tokens[n - 1 - i] != tokens[n - 1 - i - period] {
                    matches = false
                    break
                }
            }
            if matches { return true }
        }
        return false
    }

    private static func compressionRatio(of tokens: [Int]) -> Float {
        guard tokens.count >= 8 else { return 1.0 }
        let int32s = tokens.map(Int32.init)
        let data = int32s.withUnsafeBufferPointer { Data(buffer: $0) }
        guard let compressed = try? (data as NSData).compressed(using: .zlib), compressed.length > 0 else {
            return 1.0
        }
        return Float(data.count) / Float(compressed.length)
    }
}
