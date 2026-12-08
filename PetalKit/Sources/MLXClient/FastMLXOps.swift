import AVFoundation
import Foundation
import MLX
import MLXFFT
import MLXNN

// MARK: - Compiled Elementwise & Norm Fusions

/// Fused SwiGLU kernel `silu(gate) * up` (shapeless-safe, no internal slice).
let compiledSwiGLU: @Sendable (MLXArray, MLXArray) -> MLXArray = MLX.compile(shapeless: true) { gate, up in
    silu(gate) * up
}

/// Fused SwiGLU over a concatenated `[..., 2 * hidden]` gate+up projection output.
@inline(__always)
func compiledSwiGLUSplit(_ gateUp: MLXArray) -> MLXArray {
    let splitIdx = gateUp.dim(-1) / 2
    let gate = gateUp[.ellipsis, 0..<splitIdx]
    let up = gateUp[.ellipsis, splitIdx...]
    return compiledSwiGLU(gate, up)
}

/// Fused residual add + RMSNorm (eps = 1e-6, Qwen3). Returns `[h, normed]`.
let compiledAddRMSNorm1e6: @Sendable ([MLXArray]) -> [MLXArray] = MLX.compile(shapeless: true) { args in
    let h = args[0] + args[1]
    let normed = MLXFast.rmsNorm(h, weight: args[2], eps: 1e-6)
    return [h, normed]
}

/// Fused residual add + RMSNorm (eps = 1e-5, Voxtral). Returns `[h, normed]`.
let compiledAddRMSNorm1e5: @Sendable ([MLXArray]) -> [MLXArray] = MLX.compile(shapeless: true) { args in
    let h = args[0] + args[1]
    let normed = MLXFast.rmsNorm(h, weight: args[2], eps: 1e-5)
    return [h, normed]
}

/// Fused residual add + LayerNorm (eps = 1e-5, Qwen3 audio encoder). Returns `[h, normed]`.
let compiledAddLayerNorm1e5: @Sendable ([MLXArray]) -> [MLXArray] = MLX.compile(shapeless: true) { args in
    let h = args[0] + args[1]
    let normed = MLXFast.layerNorm(h, weight: args[2], bias: args[3], eps: 1e-5)
    return [h, normed]
}

/// Fused GELU (exact) for encoder activations.
let compiledGelu: @Sendable (MLXArray) -> MLXArray = MLX.compile(shapeless: true) { x in
    gelu(x)
}

/// Fused power spectrum -> Whisper-style dynamic log-mel normalization (Qwen3).
/// Inputs: `[rfftComplex, melFilters]`. Returns `[logMel]`.
let compiledQwenMelTail: @Sendable ([MLXArray]) -> [MLXArray] = MLX.compile(shapeless: true) { args in
    let freqs = args[0]
    let filters = args[1]
    let magnitudes = MLX.abs(freqs).square()
    var mel = MLX.matmul(magnitudes, filters)
    mel = MLX.maximum(mel, MLXArray(Float(1e-10)))
    mel = MLX.log10(mel)
    let maxVal = mel.max()
    mel = MLX.maximum(mel, maxVal - MLXArray(Float(8.0)))
    mel = (mel + MLXArray(Float(4.0))) / MLXArray(Float(4.0))
    return [mel]
}

/// Fused power spectrum -> fixed-max log-mel normalization (Voxtral).
/// Inputs: `[rfftComplex, melFiltersT, minValScalar]`. Returns `[logMel]` (`[nMels, nFrames]`).
let compiledVoxtralMelTail: @Sendable ([MLXArray]) -> [MLXArray] = MLX.compile(shapeless: true) { args in
    let freqs = args[0]
    let filtersT = args[1]
    let minVal = args[2]
    let magnitudes = MLX.abs(freqs).square().transposed(1, 0)
    var mel = MLX.matmul(filtersT, magnitudes)
    mel = MLX.maximum(mel, MLXArray(Float(1e-10)))
    var logSpec = MLX.log10(mel)
    logSpec = MLX.maximum(logSpec, minVal)
    logSpec = (logSpec + MLXArray(Float(4.0))) / MLXArray(Float(4.0))
    return [logSpec]
}

/// Box for frozen, already-evaluated MLXArray constants captured in `@Sendable` compiled closures.
struct SendableMLXArray: @unchecked Sendable {
    let value: MLXArray
}

// MARK: - Lightweight Linear & Embedding Primitives

enum FastLinear: @unchecked Sendable {
    case dense(weight: MLXArray, bias: MLXArray?)
    case quantized(
        weight: MLXArray,
        scales: MLXArray,
        biases: MLXArray?,
        bias: MLXArray?,
        groupSize: Int,
        bits: Int,
        mode: QuantizationMode
    )

    @inline(__always)
    func callAsFunction(_ x: MLXArray) -> MLXArray {
        switch self {
        case let .dense(weight, bias):
            if let bias {
                return MLX.addMM(bias, x, weight.T)
            }
            return MLX.matmul(x, weight.T)
        case let .quantized(weight, scales, biases, bias, groupSize, bits, mode):
            let out = MLX.quantizedMM(
                x, weight, scales: scales, biases: biases,
                transpose: true, groupSize: groupSize, bits: bits, mode: mode
            )
            if let bias {
                return out + bias
            }
            return out
        }
    }

    var arrays: [MLXArray] {
        switch self {
        case let .dense(weight, bias):
            return bias.map { [weight, $0] } ?? [weight]
        case let .quantized(weight, scales, biases, bias, _, _, _):
            var result = [weight, scales]
            if let biases { result.append(biases) }
            if let bias { result.append(bias) }
            return result
        }
    }

    static func load(
        prefix: String,
        from weights: [String: MLXArray],
        groupSize: Int,
        bits: Int,
        mode: QuantizationMode
    ) throws -> FastLinear {
        guard let weight = weights["\(prefix).weight"] else {
            throw FastMLXError.missingWeight("\(prefix).weight")
        }
        let bias = weights["\(prefix).bias"]
        if let scales = weights["\(prefix).scales"] {
            return .quantized(
                weight: weight,
                scales: scales,
                biases: weights["\(prefix).biases"],
                bias: bias,
                groupSize: groupSize,
                bits: bits,
                mode: mode
            )
        }
        return .dense(weight: weight, bias: bias)
    }

    /// Horizontally fuse multiple linear layers that share the same input into a single matmul.
    /// Concatenates weights (and quantization scales/biases) along the output axis (axis 0),
    /// which is mathematically bit-identical for affine/mxfp4 quantization along the input axis.
    static func fuse(_ layers: [FastLinear]) throws -> FastLinear {
        precondition(!layers.isEmpty)
        if layers.count == 1 { return layers[0] }

        switch layers[0] {
        case .dense:
            var wList: [MLXArray] = []
            var bList: [MLXArray] = []
            var anyBias = false
            var biasDType: DType = .float16
            for layer in layers {
                guard case let .dense(w, b) = layer else {
                    throw FastMLXError.incompatibleFusion
                }
                wList.append(w)
                if let b {
                    anyBias = true
                    biasDType = b.dtype
                    bList.append(b)
                }
            }
            let fusedWeight = MLX.concatenated(wList, axis: 0)
            let fusedBias: MLXArray?
            if anyBias {
                var fullBiases: [MLXArray] = []
                for layer in layers {
                    if case let .dense(w, b) = layer {
                        if let b {
                            fullBiases.append(b)
                        } else {
                            fullBiases.append(MLXArray.zeros([w.dim(0)], dtype: biasDType))
                        }
                    }
                }
                fusedBias = MLX.concatenated(fullBiases, axis: 0)
            } else {
                fusedBias = nil
            }
            return .dense(weight: fusedWeight, bias: fusedBias)

        case let .quantized(_, _, _, _, groupSize, bits, mode):
            var wList: [MLXArray] = []
            var sList: [MLXArray] = []
            var qbList: [MLXArray] = []
            var hasQBiases = false
            var anyBias = false
            var biasDType: DType = .float16
            for layer in layers {
                guard case let .quantized(w, s, qb, b, g, bt, m) = layer,
                      g == groupSize, bt == bits, m == mode
                else {
                    throw FastMLXError.incompatibleFusion
                }
                wList.append(w)
                sList.append(s)
                if let qb {
                    hasQBiases = true
                    qbList.append(qb)
                }
                if let b {
                    anyBias = true
                    biasDType = b.dtype
                }
            }
            let fusedWeight = MLX.concatenated(wList, axis: 0)
            let fusedScales = MLX.concatenated(sList, axis: 0)
            let fusedQBiases = hasQBiases ? MLX.concatenated(qbList, axis: 0) : nil
            let fusedBias: MLXArray?
            if anyBias {
                var fullBiases: [MLXArray] = []
                for layer in layers {
                    if case let .quantized(w, _, _, b, _, _, _) = layer {
                        if let b {
                            fullBiases.append(b)
                        } else {
                            fullBiases.append(MLXArray.zeros([w.dim(0)], dtype: biasDType))
                        }
                    }
                }
                fusedBias = MLX.concatenated(fullBiases, axis: 0)
            } else {
                fusedBias = nil
            }
            return .quantized(
                weight: fusedWeight,
                scales: fusedScales,
                biases: fusedQBiases,
                bias: fusedBias,
                groupSize: groupSize,
                bits: bits,
                mode: mode
            )
        }
    }
}

enum FastEmbedding: @unchecked Sendable {
    case dense(weight: MLXArray)
    case quantized(
        weight: MLXArray,
        scales: MLXArray,
        biases: MLXArray?,
        groupSize: Int,
        bits: Int,
        mode: QuantizationMode
    )

    var dtype: DType {
        switch self {
        case let .dense(weight): return weight.dtype
        case let .quantized(_, scales, _, _, _, _): return scales.dtype
        }
    }

    var arrays: [MLXArray] {
        switch self {
        case let .dense(weight): return [weight]
        case let .quantized(weight, scales, biases, _, _, _):
            return biases.map { [weight, scales, $0] } ?? [weight, scales]
        }
    }

    @inline(__always)
    func embed(_ ids: MLXArray) -> MLXArray {
        switch self {
        case let .dense(weight):
            return weight[ids]
        case let .quantized(weight, scales, biases, groupSize, bits, mode):
            return MLX.dequantized(
                weight[ids],
                scales: scales[ids],
                biases: biases.map { $0[ids] },
                groupSize: groupSize,
                bits: bits,
                mode: mode
            )
        }
    }

    @inline(__always)
    func asLinear(_ x: MLXArray) -> MLXArray {
        switch self {
        case let .dense(weight):
            return MLX.matmul(x, weight.T)
        case let .quantized(weight, scales, biases, groupSize, bits, mode):
            return MLX.quantizedMM(
                x, weight, scales: scales, biases: biases,
                transpose: true, groupSize: groupSize, bits: bits, mode: mode
            )
        }
    }

    static func load(
        prefix: String,
        from weights: [String: MLXArray],
        groupSize: Int,
        bits: Int,
        mode: QuantizationMode
    ) throws -> FastEmbedding {
        guard let weight = weights["\(prefix).weight"] else {
            throw FastMLXError.missingWeight("\(prefix).weight")
        }
        if let scales = weights["\(prefix).scales"] {
            return .quantized(
                weight: weight,
                scales: scales,
                biases: weights["\(prefix).biases"],
                groupSize: groupSize,
                bits: bits,
                mode: mode
            )
        }
        return .dense(weight: weight)
    }

    /// Quantize a dense embedding table on GPU (e.g., FP16 -> 8-bit affine) to halve lm_head bandwidth.
    func quantizedIfDense(groupSize: Int = 64, bits: Int = 8, mode: QuantizationMode = .affine) -> FastEmbedding {
        guard case let .dense(weight) = self else { return self }
        let (qw, qs, qb) = MLX.quantized(weight, groupSize: groupSize, bits: bits, mode: mode)
        return .quantized(weight: qw, scales: qs, biases: qb, groupSize: groupSize, bits: bits, mode: mode)
    }
}

// MARK: - Preallocated Contiguous KV Cache ([B, nKvHeads, capacity, headDim])

final class FastKVCache {
    var keys: MLXArray
    var values: MLXArray
    var offset: Int = 0
    let slidingWindow: Int?
    private let growthBlock: Int

    init(
        batchSize: Int = 1,
        nKvHeads: Int,
        headDim: Int,
        initialCapacity: Int,
        dtype: DType,
        slidingWindow: Int? = nil,
        growthBlock: Int = 256
    ) {
        let cap = max(growthBlock, ((initialCapacity + growthBlock - 1) / growthBlock) * growthBlock)
        self.keys = MLXArray.zeros([batchSize, nKvHeads, cap, headDim], dtype: dtype)
        self.values = MLXArray.zeros([batchSize, nKvHeads, cap, headDim], dtype: dtype)
        self.slidingWindow = slidingWindow
        self.growthBlock = growthBlock
    }

    @inline(__always)
    func update(keys newKeys: MLXArray, values newValues: MLXArray) -> (MLXArray, MLXArray) {
        let n = newKeys.dim(2)
        let prev = offset
        let nextOffset = prev + n
        let capacity = keys.dim(2)

        if nextOffset > capacity {
            let newCap = ((nextOffset + growthBlock - 1) / growthBlock) * growthBlock
            let extra = newCap - capacity
            let padK = MLXArray.zeros([keys.dim(0), keys.dim(1), extra, keys.dim(3)], dtype: keys.dtype)
            let padV = MLXArray.zeros([values.dim(0), values.dim(1), extra, values.dim(3)], dtype: values.dtype)
            keys = MLX.concatenated([keys, padK], axis: 2)
            values = MLX.concatenated([values, padV], axis: 2)
        }

        keys[0..., 0..., prev..<nextOffset, 0...] = newKeys
        values[0..., 0..., prev..<nextOffset, 0...] = newValues
        offset = nextOffset

        if let window = slidingWindow, nextOffset > window {
            let start = nextOffset - window
            return (keys[0..., 0..., start..<nextOffset, 0...], values[0..., 0..., start..<nextOffset, 0...])
        }
        return (keys[0..., 0..., 0..<nextOffset, 0...], values[0..., 0..., 0..<nextOffset, 0...])
    }
}

/// Helper to collect `[token, k0, v0, k1, v1, ...]` so `asyncEval` settles KV cache slice-update
/// chains every step, enabling MLX in-place buffer donation instead of per-token KV copies.
@inline(__always)
func asyncEvalWithCaches(_ token: MLXArray, caches: [FastKVCache]) {
    var arrays: [MLXArray] = []
    arrays.reserveCapacity(1 + caches.count * 2)
    arrays.append(token)
    for cache in caches {
        arrays.append(cache.keys)
        arrays.append(cache.values)
    }
    asyncEval(arrays)
}

// MARK: - Cached Slaney Mel Frontend (Pure GPU)

struct FastMelFrontend {
    let window: MLXArray          // [nFft]
    let filters: MLXArray         // [nFreqs, nMels]
    let filtersT: MLXArray        // [nMels, nFreqs]
    let reversePadIdx: MLXArray   // [nFft / 2] int32 reversed indices for GPU reflect pad
    let nFft: Int
    let hopLength: Int

    init(sampleRate: Int = 16000, nFft: Int = 400, hopLength: Int = 160, nMels: Int = 128) {
        self.nFft = nFft
        self.hopLength = hopLength

        // Periodic Hann window matching torch.hann_window(nFft, periodic=True)
        var win = [Float](repeating: 0, count: nFft)
        let twoPiOverN = 2.0 * Float.pi / Float(nFft)
        for n in 0..<nFft {
            win[n] = 0.5 * (1.0 - cos(twoPiOverN * Float(n)))
        }
        let winArr = MLXArray(win)

        // Slaney mel filterbank matching WhisperFeatureExtractor / Voxtral
        let fMin: Float = 0
        let fMax: Float = Float(sampleRate) / 2.0
        let nFreqs = nFft / 2 + 1

        let fSp: Float = 200.0 / 3.0
        let minLogHz: Float = 1000.0
        let minLogMel = (minLogHz - fMin) / fSp
        let logStep = log(Float(6.4)) / 27.0

        func hzToMel(_ freq: Float) -> Float {
            freq < minLogHz ? (freq - fMin) / fSp : minLogMel + log(freq / minLogHz) / logStep
        }
        func melToHz(_ mel: Float) -> Float {
            mel < minLogMel ? fMin + fSp * mel : minLogHz * exp(logStep * (mel - minLogMel))
        }

        let mMin = hzToMel(fMin)
        let mMax = hzToMel(fMax)
        var fPts = [Float](repeating: 0, count: nMels + 2)
        for i in 0..<(nMels + 2) {
            fPts[i] = melToHz(mMin + Float(i) * (mMax - mMin) / Float(nMels + 1))
        }

        var flat = [Float](repeating: 0, count: nFreqs * nMels)
        for i in 0..<nFreqs {
            let freq = Float(i) * Float(sampleRate) / Float(nFft)
            let rowBase = i * nMels
            for j in 0..<nMels {
                let low = fPts[j]
                let center = fPts[j + 1]
                let high = fPts[j + 2]
                let enorm = 2.0 / (high - low)
                if freq >= low && freq < center {
                    flat[rowBase + j] = ((freq - low) / (center - low)) * enorm
                } else if freq >= center && freq <= high {
                    flat[rowBase + j] = ((high - freq) / (high - center)) * enorm
                }
            }
        }
        let filtersArr = MLXArray(flat).reshaped([nFreqs, nMels])
        let filtersTArr = filtersArr.transposed(1, 0)
        let pad = nFft / 2
        let revArr = MLXArray((0..<pad).reversed().map(Int32.init))

        eval(winArr, filtersArr, filtersTArr, revArr)
        self.window = winArr
        self.filters = filtersArr
        self.filtersT = filtersTArr
        self.reversePadIdx = revArr
    }

    /// Pure-GPU reflect padding by `nFft / 2` on both ends (falls back to general reflect for tiny clips).
    private func reflectPad(_ audio: MLXArray) -> MLXArray {
        let pad = nFft / 2
        let audioLen = audio.dim(0)
        if audioLen > pad {
            let prefix = audio[1..<(pad + 1)][reversePadIdx]
            let suffix = audio[(audioLen - pad - 1)..<(audioLen - 1)][reversePadIdx]
            return MLX.concatenated([prefix, audio, suffix], axis: 0)
        }
        // Fallback for extremely short waveforms (< 200 samples = 12.5 ms)
        let samples = audio.asType(.float32).asArray(Float.self)
        guard !samples.isEmpty else { return MLXArray.zeros([2 * pad], type: Float.self) }
        func reflectIndex(_ idx: Int, count: Int) -> Int {
            if count <= 1 { return 0 }
            var i = idx
            while i < 0 || i >= count {
                i = i < 0 ? -i : 2 * count - i - 2
            }
            return i
        }
        var out = [Float](repeating: 0, count: samples.count + 2 * pad)
        for i in 0..<out.count {
            out[i] = samples[reflectIndex(i - pad, count: samples.count)]
        }
        return MLXArray(out)
    }

    /// Qwen3 Whisper-style mel spectrogram `[numFrames, nMels]` in float32.
    func qwenMelSpectrogram(_ audio: MLXArray) -> MLXArray {
        let audio1D = audio.ndim > 1 ? audio.mean(axis: -1) : audio
        let padded = reflectPad(audio1D.asType(.float32))
        let numFrames = 1 + (padded.dim(0) - nFft) / hopLength
        let frames = asStrided(padded, [numFrames, nFft], strides: [hopLength, 1], offset: 0)
        let freqs = MLXFFT.rfft(frames * window, axis: 1)
        let kept = numFrames > 1 ? freqs[0..<(numFrames - 1)] : freqs
        return compiledQwenMelTail([kept, filters])[0]
    }

    /// Voxtral fixed-max log-mel spectrogram `[nMels, numFrames]` in float32.
    func voxtralMelSpectrogram(_ audio: MLXArray, globalLogMelMax: Float) -> MLXArray {
        let audio1D = audio.ndim > 1 ? audio.reshaped([-1]) : audio
        let padded = reflectPad(audio1D.asType(.float32))
        let nFrames = 1 + max(0, (padded.dim(0) - nFft) / hopLength)
        guard nFrames > 1 else {
            return MLXArray.zeros([filtersT.dim(0), 0], type: Float.self)
        }
        let frames = asStrided(padded, [nFrames, nFft], strides: [hopLength, 1], offset: 0)
        let freqs = MLXFFT.rfft(frames * window, axis: -1)
        let kept = freqs[0..<(nFrames - 1), 0...]
        return compiledVoxtralMelTail([kept, filtersT, MLXArray(globalLogMelMax - 8.0)])[0]
    }
}

// MARK: - Fast Mono Audio Loader

/// Reads a WAV/audio file directly into a 1D float32 `MLXArray` at `targetSampleRate`.
/// Fast path reads 16 kHz mono files in a single `AVAudioPCMBuffer` without chunk copies.
func fastLoadAudioArray(from url: URL, targetSampleRate: Int) throws -> MLXArray {
    let audioFile = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
    let format = audioFile.processingFormat
    let totalFrames = Int(audioFile.length)
    guard totalFrames > 0 else { return MLXArray.zeros([0], dtype: .float32) }

    let sourceRate = Int(format.sampleRate)
    let channels = Int(format.channelCount)

    if channels == 1 && sourceRate == targetSampleRate {
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(totalFrames)) else {
            throw FastMLXError.audioReadFailed
        }
        try audioFile.read(into: buffer)
        let count = Int(buffer.frameLength)
        guard let ptr = buffer.floatChannelData?[0], count > 0 else {
            return MLXArray.zeros([0], dtype: .float32)
        }
        return MLXArray(UnsafeBufferPointer(start: ptr, count: count))
    }

    // General multi-channel / resampling path
    let capacity = AVAudioFrameCount(min(totalFrames, 65_536))
    guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else {
        throw FastMLXError.audioReadFailed
    }
    var samples: [Float] = []
    samples.reserveCapacity(totalFrames)
    while audioFile.framePosition < audioFile.length {
        let prev = audioFile.framePosition
        try audioFile.read(into: buffer)
        let frames = Int(buffer.frameLength)
        guard frames > 0, let channelData = buffer.floatChannelData else { break }
        let start = samples.count
        samples.append(contentsOf: UnsafeBufferPointer(start: channelData[0], count: frames))
        if channels > 1 {
            let inv = 1.0 / Float(channels)
            for ch in 1..<channels {
                let src = channelData[ch]
                for i in 0..<frames { samples[start + i] += src[i] }
            }
            for i in 0..<frames { samples[start + i] *= inv }
        }
        if audioFile.framePosition <= prev { break }
    }

    if sourceRate == targetSampleRate {
        return MLXArray(samples)
    }

    guard let inFmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(sourceRate), channels: 1, interleaved: false),
          let outFmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(targetSampleRate), channels: 1, interleaved: false),
          let converter = AVAudioConverter(from: inFmt, to: outFmt),
          let inBuf = AVAudioPCMBuffer(pcmFormat: inFmt, frameCapacity: AVAudioFrameCount(samples.count))
    else {
        throw FastMLXError.audioReadFailed
    }
    inBuf.frameLength = AVAudioFrameCount(samples.count)
    samples.withUnsafeBufferPointer { src in
        if let base = src.baseAddress {
            memcpy(inBuf.floatChannelData![0], base, samples.count * MemoryLayout<Float>.size)
        }
    }
    let outCap = max(1, Int(ceil(Double(samples.count) * Double(targetSampleRate) / Double(sourceRate))) + 64)
    guard let outBuf = AVAudioPCMBuffer(pcmFormat: outFmt, frameCapacity: AVAudioFrameCount(outCap)) else {
        throw FastMLXError.audioReadFailed
    }
    final class OneShotBox: @unchecked Sendable {
        var sent = false
        let buf: AVAudioPCMBuffer
        init(_ buf: AVAudioPCMBuffer) { self.buf = buf }
    }
    let box = OneShotBox(inBuf)
    var err: NSError?
    _ = converter.convert(to: outBuf, error: &err) { _, status in
        if box.sent {
            status.pointee = .endOfStream
            return nil
        }
        box.sent = true
        status.pointee = .haveData
        return box.buf
    }
    if err != nil { throw FastMLXError.audioReadFailed }
    let outCount = Int(outBuf.frameLength)
    guard let outPtr = outBuf.floatChannelData?[0], outCount > 0 else {
        return MLXArray.zeros([0], dtype: .float32)
    }
    return MLXArray(UnsafeBufferPointer(start: outPtr, count: outCount))
}

// MARK: - Balanced Low-Energy Audio Chunking

/// Splits audio longer than `maxChunkDuration` into `ceil(duration / maxChunkDuration)`
/// evenly balanced chunks cut at local minimum-energy (silence) boundaries.
/// Equalizing chunk lengths maximizes batched GPU decode efficiency (minimizes `max(chunkLen)`).
func splitAudioBalanced(
    _ audio: MLXArray,
    sampleRate: Int = 16000,
    maxChunkDuration: Float = 30.0,
    minChunkDuration: Float = 1.0,
    searchExpandSec: Float = 5.0,
    minWindowMs: Float = 100.0
) -> [MLXArray] {
    let wav = audio.ndim > 1 ? audio.mean(axis: -1) : audio
    let totalSamples = wav.dim(0)
    let totalSec = Float(totalSamples) / Float(sampleRate)
    let minSamples = Int(minChunkDuration * Float(sampleRate))

    if totalSec <= maxChunkDuration {
        if totalSamples < minSamples {
            return [MLX.padded(wav, widths: [IntOrPair((0, minSamples - totalSamples))])]
        }
        return [wav]
    }

    let numChunks = max(2, Int(ceil(Double(totalSec) / Double(maxChunkDuration))))
    let idealChunkSamples = Double(totalSamples) / Double(numChunks)
    let effectiveSearchSec = min(searchExpandSec, Float(idealChunkSamples / Double(sampleRate)) * 0.25)
    let searchSamples = Int(effectiveSearchSec * Float(sampleRate))
    let minWindowSamples = max(1, Int(minWindowMs * Float(sampleRate) / 1000.0))

    var chunks: [MLXArray] = []
    chunks.reserveCapacity(numChunks)
    var startSample = 0

    for cutIndex in 1..<numChunks {
        let target = Int((Double(cutIndex) * idealChunkSamples).rounded())
        let minAllowed = startSample + max(sampleRate, minWindowSamples)
        let maxAllowed = totalSamples - max(sampleRate, minWindowSamples)
        guard minAllowed < maxAllowed else { break }

        let searchStart = max(minAllowed, target - searchSamples)
        let searchEnd = min(maxAllowed, target + searchSamples)
        let cutSample: Int

        if searchEnd - searchStart > minWindowSamples {
            let region = wav[searchStart..<searchEnd].asArray(Float.self)
            let energyLen = region.count - minWindowSamples + 1
            var windowSum: Float = 0
            for i in 0..<minWindowSamples {
                windowSum += region[i] * region[i]
            }
            var minIdx = 0
            var minSum = windowSum
            for i in 1..<energyLen {
                let oldVal = region[i - 1]
                let newVal = region[i + minWindowSamples - 1]
                windowSum += newVal * newVal - oldVal * oldVal
                if windowSum < minSum {
                    minSum = windowSum
                    minIdx = i
                }
            }
            cutSample = searchStart + minIdx + minWindowSamples / 2
        } else {
            cutSample = min(max(target, minAllowed), maxAllowed)
        }

        var chunk = wav[startSample..<cutSample]
        if chunk.dim(0) < minSamples {
            chunk = MLX.padded(chunk, widths: [IntOrPair((0, minSamples - chunk.dim(0)))])
        }
        chunks.append(chunk)
        startSample = cutSample
    }

    if startSample < totalSamples {
        var tail = wav[startSample..<totalSamples]
        if tail.dim(0) < minSamples {
            tail = MLX.padded(tail, widths: [IntOrPair((0, minSamples - tail.dim(0)))])
        }
        chunks.append(tail)
    }

    return chunks
}

// MARK: - Wired Memory Ticket Helper

enum MLXMemoryTuning {
    private static let policy = WiredSumPolicy(id: UUID(uuidString: "A4B7C2D1-8E3F-4B9A-9C12-7F6E5D4C3B2A")!)

    /// Acquire a wired memory ticket sized for the loaded model so Metal keeps weights resident.
    static func makeWiredTicket(bytes: Int) -> WiredMemoryTicket {
        let maxRec = GPU.maxRecommendedWorkingSetBytes() ?? (4 * 1024 * 1024 * 1024)
        let target = min(bytes, Int(Double(maxRec) * 0.75))
        return WiredMemoryTicket(size: max(0, target), policy: policy, manager: .shared, kind: .active)
    }
}

// MARK: - Errors

enum FastMLXError: LocalizedError {
    case missingWeight(String)
    case incompatibleFusion
    case audioReadFailed
    case tokenizerLoadFailed(String)

    var errorDescription: String? {
        switch self {
        case let .missingWeight(key): "Missing model weight: \(key)"
        case .incompatibleFusion: "Incompatible linear layers for horizontal fusion."
        case .audioReadFailed: "Failed to read audio samples."
        case let .tokenizerLoadFailed(msg): "Failed to load tokenizer: \(msg)"
        }
    }
}
