import Accelerate
@preconcurrency import CoreML
import Foundation
import Metal

// Self-contained Cohere Transcribe pipeline (cache-external decoder):
//   1. Mel spectrogram matches FilterbankFeatures (n_fft=512, preemph,
//      slaney mel, natural-log + 2^-24 guard, per-feature CMVN ddof=1).
//   2. Cross-attention mask: additive, -1e4 for padded encoder frames
//      (valid = ceil(feature_length * 438 / 3500)).
//   3. Decode: repetition penalty + no-repeat n-gram + SentencePiece
//      byte-fallback detokenization so CJK comes out as real characters.
//
// Supports mixed-precision: load the encoder and decoder from different
// directories (e.g. INT8 encoder for speed, FP16 decoder for quality).

private let pipelineLogger = AppLogger(category: "CoherePipeline")

// MARK: - Error type

public enum CohereAsrError: Error, LocalizedError {
    case modelNotFound(String)
    case encodingFailed(String)
    case decodingFailed(String)
    case invalidInput(String)
    case generationFailed(String)

    public var errorDescription: String? {
        switch self {
        case .modelNotFound(let msg): return "Model not found: \(msg)"
        case .encodingFailed(let msg): return "Encoding failed: \(msg)"
        case .decodingFailed(let msg): return "Decoding failed: \(msg)"
        case .invalidInput(let msg): return "Invalid input: \(msg)"
        case .generationFailed(let msg): return "Generation failed: \(msg)"
        }
    }
}

// MARK: - Mel spectrogram (FilterbankFeatures-compatible)

@available(macOS 14, iOS 17, *)
public final class CohereMelSpectrogram {

    public struct Config: Sendable {
        public let sampleRate: Int
        public let winLength: Int
        public let hopLength: Int
        public let nMels: Int
        public let fMin: Float
        public let fMax: Float
        public let preemph: Float
        public let magPower: Float
        public let logZeroGuard: Float
        public let cmvnEpsilon: Float

        public init(
            sampleRate: Int = 16_000,
            winLength: Int = 400,
            hopLength: Int = 160,
            nMels: Int = 128,
            fMin: Float = 0.0,
            fMax: Float = 8_000.0,
            preemph: Float = 0.97,
            magPower: Float = 2.0,
            logZeroGuard: Float = 5.960_464_5e-08,  // 2^-24
            cmvnEpsilon: Float = 1.0e-5
        ) {
            self.sampleRate = sampleRate
            self.winLength = winLength
            self.hopLength = hopLength
            self.nMels = nMels
            self.fMin = fMin
            self.fMax = fMax
            self.preemph = preemph
            self.magPower = magPower
            self.logZeroGuard = logZeroGuard
            self.cmvnEpsilon = cmvnEpsilon
        }
    }

    public let config: Config
    public let nFFT: Int
    private let paddedWindow: [Float]
    private let melFilter: [[Float]]
    private let fftSetup: vDSP.FFT<DSPSplitComplex>
    internal let fastMel: FastMelSpectrogram

    public init(config: Config = Config()) {
        self.config = config
        self.nFFT = Self.nextPowerOfTwo(atLeast: config.winLength)
        self.fastMel = FastMelSpectrogram(
            sampleRate: config.sampleRate,
            nFFT: self.nFFT,
            winLength: config.winLength,
            hopLength: config.hopLength,
            nMels: config.nMels,
            fMin: config.fMin,
            fMax: config.fMax,
            preemph: config.preemph,
            logZeroGuard: config.logZeroGuard,
            cmvnEpsilon: config.cmvnEpsilon,
            paddingStyle: .constant,
            preemphEdge: .audioOnly,
            validFramesRule: .floorDiv
        )

        // Symmetric hann window (periodic=false): 0.5 * (1 - cos(2π n / (N-1))).
        var hann = [Float](repeating: 0, count: config.winLength)
        if config.winLength > 1 {
            let denom = Float(config.winLength - 1)
            for n in 0..<config.winLength {
                hann[n] = 0.5 * (1.0 - cos(2.0 * .pi * Float(n) / denom))
            }
        }

        // torch.stft zero-pads the window symmetrically to n_fft.
        var padded = [Float](repeating: 0, count: self.nFFT)
        if config.winLength < self.nFFT {
            let padLeft = (self.nFFT - config.winLength) / 2
            for n in 0..<config.winLength { padded[padLeft + n] = hann[n] }
        } else {
            padded = hann
        }
        self.paddedWindow = padded

        self.melFilter = Self.slaneyMelFilter(
            sampleRate: config.sampleRate, nFFT: self.nFFT,
            nMels: config.nMels, fMin: config.fMin, fMax: config.fMax)

        let log2n = vDSP_Length(Int(log2(Double(self.nFFT))))
        guard let setup = vDSP.FFT(log2n: log2n, radix: .radix2, ofType: DSPSplitComplex.self) else {
            fatalError("vDSP.FFT setup failed for n=\(self.nFFT)")
        }
        self.fftSetup = setup
    }

    public func validFrameCount(forSamples n: Int) -> Int { max(0, n) / config.hopLength }

    /// Fast Accelerate/BLAS path: compute padded normalized log-mel directly into a
    /// `[1, nMels, fixedFrames]` Float32 `MLMultiArray` without intermediate `[[Float]]` copies.
    @discardableResult
    public func computeInto(
        audio: [Float],
        destination: MLMultiArray,
        workspace: FastMelSpectrogram.Workspace? = nil
    ) -> Int {
        let fixedFrames = destination.shape[2].intValue
        let maxSamples = fixedFrames * config.hopLength
        return audio.withUnsafeBufferPointer { buf in
            fastMel.computeInto(
                audio: buf,
                validCount: min(audio.count, maxSamples),
                windowSamples: maxSamples,
                destination: destination,
                workspace: workspace
            )
        }
    }

    public struct Output {
        public let mel: [[Float]]  // (nMels, nFrames)
        public let validFrames: Int
    }

    public func compute(audio: [Float]) -> Output {
        var samples = audio
        let validFrames = validFrameCount(forSamples: samples.count)

        // Preemphasis over valid samples only.
        if config.preemph != 0, samples.count > 1 {
            var filtered = [Float](repeating: 0, count: samples.count)
            filtered[0] = samples[0]
            for i in 1..<samples.count {
                filtered[i] = samples[i] - config.preemph * samples[i - 1]
            }
            samples = filtered
        }

        // center=True, constant padding.
        let padSize = nFFT / 2
        var padded = [Float](repeating: 0, count: samples.count + 2 * padSize)
        for i in 0..<samples.count { padded[padSize + i] = samples[i] }

        let nFrames = 1 + (padded.count - nFFT) / config.hopLength
        let nBins = nFFT / 2 + 1

        var power = [Float](repeating: 0, count: nBins * nFrames)

        let halfN = nFFT / 2
        var realp = [Float](repeating: 0, count: halfN)
        var imagp = [Float](repeating: 0, count: halfN)
        var windowed = [Float](repeating: 0, count: nFFT)

        for frame in 0..<nFrames {
            let start = frame * config.hopLength
            vDSP_vmul(
                UnsafePointer(padded).advanced(by: start), 1,
                paddedWindow, 1,
                &windowed, 1,
                vDSP_Length(nFFT))

            // Pack to split-complex.
            windowed.withUnsafeBufferPointer { buf in
                guard let base = buf.baseAddress else { return }
                base.withMemoryRebound(to: DSPComplex.self, capacity: halfN) { cbuf in
                    realp.withUnsafeMutableBufferPointer { rBuf in
                        imagp.withUnsafeMutableBufferPointer { iBuf in
                            var split = DSPSplitComplex(
                                realp: rBuf.baseAddress!, imagp: iBuf.baseAddress!)
                            vDSP_ctoz(cbuf, 2, &split, 1, vDSP_Length(halfN))
                        }
                    }
                }
            }

            realp.withUnsafeMutableBufferPointer { rBuf in
                imagp.withUnsafeMutableBufferPointer { iBuf in
                    var split = DSPSplitComplex(
                        realp: rBuf.baseAddress!, imagp: iBuf.baseAddress!)
                    fftSetup.forward(input: split, output: &split)
                }
            }

            // vDSP packed: realp[0] = DC real, imagp[0] = Nyquist real.
            // Interior bins (1..<halfN): (realp[k], imagp[k]). Scale by 0.5 to
            // match numpy/torch rfft.
            let scale: Float = 0.5
            let dcMag = abs(realp[0] * scale)
            power[0 * nFrames + frame] = pow(dcMag, config.magPower)
            let nyMag = abs(imagp[0] * scale)
            power[(nBins - 1) * nFrames + frame] = pow(nyMag, config.magPower)
            for k in 1..<halfN {
                let r = realp[k] * scale
                let im = imagp[k] * scale
                let mag = sqrt(r * r + im * im)
                power[k * nFrames + frame] = pow(mag, config.magPower)
            }
        }

        // Mel filterbank.
        var mel = [[Float]](repeating: [Float](repeating: 0, count: nFrames), count: config.nMels)
        for m in 0..<config.nMels {
            let filt = melFilter[m]
            for f in 0..<nFrames {
                var sum: Float = 0
                for k in 0..<nBins { sum += filt[k] * power[k * nFrames + f] }
                mel[m][f] = sum
            }
        }

        // Natural log with additive guard.
        for m in 0..<config.nMels {
            for f in 0..<nFrames {
                mel[m][f] = log(mel[m][f] + config.logZeroGuard)
            }
        }

        // Per-feature CMVN (ddof=1) over valid frames.
        if validFrames > 1 {
            for m in 0..<config.nMels {
                var mean: Float = 0
                for f in 0..<validFrames { mean += mel[m][f] }
                mean /= Float(validFrames)
                var ssq: Float = 0
                for f in 0..<validFrames {
                    let d = mel[m][f] - mean
                    ssq += d * d
                }
                let variance = ssq / Float(validFrames - 1)
                var std = sqrt(variance)
                if !std.isFinite { std = 0.0 }
                let denom = std + config.cmvnEpsilon
                for f in 0..<validFrames { mel[m][f] = (mel[m][f] - mean) / denom }
            }
        }

        // Zero invalid trailing frames.
        if validFrames < nFrames {
            for m in 0..<config.nMels {
                for f in validFrames..<nFrames { mel[m][f] = 0 }
            }
        }

        return Output(mel: mel, validFrames: validFrames)
    }

    /// Pad or truncate mel to fixed frames for the encoder's fixed input.
    public static func padOrTruncate(
        mel: [[Float]], validFrames: Int, fixedFrames: Int = 3_500
    ) -> (mel: [[Float]], featureLength: Int) {
        let nMels = mel.count
        guard nMels > 0 else { return (mel, 0) }
        let cur = mel[0].count
        if cur == fixedFrames { return (mel, min(validFrames, fixedFrames)) }
        if cur > fixedFrames {
            return (mel.map { Array($0.prefix(fixedFrames)) }, min(validFrames, fixedFrames))
        }
        let padLen = fixedFrames - cur
        let padded: [[Float]] = mel.map { $0 + [Float](repeating: 0, count: padLen) }
        return (padded, min(validFrames, fixedFrames))
    }

    private static func nextPowerOfTwo(atLeast n: Int) -> Int {
        var x = 1
        while x < n { x <<= 1 }
        return x
    }

    // MARK: Slaney mel filterbank

    private static func slaneyMelFilter(
        sampleRate: Int, nFFT: Int, nMels: Int, fMin: Float, fMax: Float
    ) -> [[Float]] {
        let nBins = nFFT / 2 + 1
        var fftFreqs = [Float](repeating: 0, count: nBins)
        for k in 0..<nBins { fftFreqs[k] = Float(sampleRate) * Float(k) / Float(nFFT) }

        let melMin = hzToMelSlaney(fMin)
        let melMax = hzToMelSlaney(fMax)
        var melPoints = [Float](repeating: 0, count: nMels + 2)
        let step = (melMax - melMin) / Float(nMels + 1)
        for i in 0..<(nMels + 2) { melPoints[i] = melMin + Float(i) * step }
        let hzPoints = melPoints.map { melToHzSlaney($0) }

        var fb = [[Float]](repeating: [Float](repeating: 0, count: nBins), count: nMels)
        for m in 0..<nMels {
            let lower = hzPoints[m]
            let center = hzPoints[m + 1]
            let upper = hzPoints[m + 2]
            let leftDen = max(center - lower, 1e-10)
            let rightDen = max(upper - center, 1e-10)
            for k in 0..<nBins {
                let f = fftFreqs[k]
                if f < lower || f > upper { continue }
                fb[m][k] = (f <= center) ? (f - lower) / leftDen : (upper - f) / rightDen
            }
            let enorm: Float = 2.0 / max(upper - lower, 1e-10)
            for k in 0..<nBins { fb[m][k] *= enorm }
        }
        return fb
    }

    private static let slaneyMinLogHz: Float = 1000.0
    private static let slaneyMinLogMel: Float = 15.0
    private static let slaneyLogStep: Float = 0.06875177742  // log(6.4) / 27

    private static func hzToMelSlaney(_ hz: Float) -> Float {
        let fSp: Float = 200.0 / 3.0
        if hz >= slaneyMinLogHz {
            return slaneyMinLogMel + log(hz / slaneyMinLogHz) / slaneyLogStep
        }
        return hz / fSp
    }

    private static func melToHzSlaney(_ mel: Float) -> Float {
        let fSp: Float = 200.0 / 3.0
        if mel >= slaneyMinLogMel {
            return slaneyMinLogHz * exp(slaneyLogStep * (mel - slaneyMinLogMel))
        }
        return fSp * mel
    }
}

// MARK: - Pipeline

@available(macOS 14, iOS 17, *)
public actor CoherePipeline {

    public struct LoadedModels: Sendable {
        public let encoder: MLModel?
        public let nativeEncoder: NativeMetalCohereEncoder?
        public let decoder: MLModel?
        public let nativeDecoder: NativeMetalCohereDecoder?
        public let vocabulary: [Int: String]
        /// Which cache-external decoder variant was loaded. Drives the
        /// `attention_mask` build at decode time without re-probing the
        /// model's input shape.
        public let decoderVariant: DecoderVariant
        /// KV-cache slots in the loaded decoder (`k_cache_0` shape `[1, H, slots, D]`).
        /// Shared by the language prompt and the generated tokens; see
        /// `resolveMaxNewTokens` for the resulting output budget.
        public let cacheLength: Int
        /// Element type the decoder was compiled with for its caches and masks.
        public let cacheDataType: MLMultiArrayDataType
        /// Compute units the encoder was loaded with.
        public let encoderComputeUnits: MLComputeUnits
        /// Compute units the decoder was loaded with.
        public let decoderComputeUnits: MLComputeUnits
    }

    private let melExtractor: CohereMelSpectrogram
    private var encoderWorkspace: EncoderWorkspace?
    private var nativeEncoderWorkspace: NativeMetalCohereEncoder.Workspace?
    private var decoderWorkspace: DecoderWorkspace?
    private var nativeDecoderWorkspace: NativeMetalCohereDecoder.Workspace?

    public init(mel: CohereMelSpectrogram = CohereMelSpectrogram()) {
        self.melExtractor = mel
    }

    /// Cache-external decoder variant selector.
    ///
    /// All variants share the same input/output contract except for the
    /// `attention_mask` shape, the KV-cache length and how position is
    /// sourced.
    public enum DecoderVariant: Sendable {
        /// `cohere_decoder_cache_external_v3.mlmodelc` — static shapes like
        /// v2 with a 256-slot KV cache. Default.
        case v3
        /// `cohere_decoder_cache_external_v2.mlmodelc` — fixed
        /// `attention_mask` shape `[1, 1, 1, 108]`, ANE-friendly.
        case v2
        /// `cohere_decoder_cache_external.mlmodelc` — dynamic
        /// `attention_mask` (`RangeDim(1, 108)`), CPU/GPU only.
        case v1

        public var compiledFileName: String {
            switch self {
            case .v3: return ModelNames.CohereTranscribe.decoderCacheExternalV3CompiledFile
            case .v2: return ModelNames.CohereTranscribe.decoderCacheExternalV2CompiledFile
            case .v1: return ModelNames.CohereTranscribe.decoderCacheExternalCompiledFile
            }
        }

        /// Whether the variant expects a full-length `[1, 1, 1, maxSeqLen]`
        /// additive causal `attention_mask`. The dynamic v1 decoder instead
        /// takes a `[1, 1, 1, step+1]` zero-filled mask.
        public var usesStaticSelfMask: Bool {
            switch self {
            case .v3, .v2: return true
            case .v1: return false
            }
        }
    }

    /// Compute units the encoder loads with unless the caller picks some.
    ///
    /// The INT8 encoder stays INT8 on the Neural Engine. Under `.all`,
    /// Core ML may route it to the GPU instead, where the 1.8 GB of INT8
    /// weights are materialised at full precision: the process keeps ~10 GB
    /// more memory resident after the first `transcribe` (12.4 GB footprint
    /// in #1045, M5 Pro, macOS 26.6) and that first call takes over a
    /// minute. On the ANE the footprint stays near 130 MB for the whole
    /// run, at the cost of a slower warm encoder (~1.2 s vs ~0.5 s per 35 s
    /// window on M5 Pro). Pass `encoderComputeUnits: .all` or `.cpuAndGPU`
    /// to opt into the GPU on machines that can afford the memory. See
    /// Documentation/ASR/Cohere.md, "Compute units and memory".
    public static let defaultEncoderComputeUnits: MLComputeUnits = .cpuAndNeuralEngine

    /// Compute units the decoder loads with unless the caller picks some.
    ///
    /// The FP16 cache-external decoder is 291 MB and ANE-resident with its
    /// static shapes. Moving it to `.all` changes its time by a few percent
    /// and adds ~100 MB, so it shares the encoder's default.
    public static let defaultDecoderComputeUnits: MLComputeUnits = .cpuAndNeuralEngine

    /// Load encoder, decoder and vocabulary from (potentially different) directories.
    ///
    /// This supports mixed-precision — e.g. INT8 encoder + FP16 decoder. Pass
    /// the same URL to both for a single-precision setup.
    ///
    /// `decoderVariant` selects which cache-external decoder file to load
    /// from `decoderDir`. The default (`.v3`) is the ANE-friendly
    /// static-shape build with a 256-slot cache; `.v2` is the 108-slot
    /// static build and `.v1` the legacy FP16 dynamic-shape decoder. The
    /// runtime reads the cache length from the loaded model and adapts the
    /// `attention_mask` build to whichever variant is loaded.
    ///
    /// Compute units are resolved per model: `encoderComputeUnits` /
    /// `decoderComputeUnits` win, then the shared `computeUnits`, then
    /// `defaultEncoderComputeUnits` / `defaultDecoderComputeUnits` (both
    /// `.cpuAndNeuralEngine`). Keep the encoder off the GPU unless you can
    /// spare ~10 GB; see `defaultEncoderComputeUnits`.
    public static func loadModels(
        encoderDir: URL,
        decoderDir: URL,
        vocabDir: URL,
        decoderVariant: DecoderVariant = .v3,
        computeUnits: MLComputeUnits? = nil,
        encoderComputeUnits: MLComputeUnits? = nil,
        decoderComputeUnits: MLComputeUnits? = nil
    ) async throws -> LoadedModels {
        let units = resolveComputeUnits(
            shared: computeUnits, encoder: encoderComputeUnits, decoder: decoderComputeUnits)
        let encoderConfig = MLModelConfiguration()
        encoderConfig.computeUnits = units.encoder
        let decoderConfig = MLModelConfiguration()
        decoderConfig.computeUnits = units.decoder

        let encoderURL = encoderDir.appendingPathComponent(
            ModelNames.CohereTranscribe.encoderCompiledFile)
        let decoderURL = decoderDir.appendingPathComponent(decoderVariant.compiledFileName)

        guard FileManager.default.fileExists(atPath: decoderURL.path) else {
            throw CohereAsrError.modelNotFound(
                "Decoder not found at \(decoderURL.path) (variant: \(decoderVariant)).")
        }

        pipelineLogger.info(
            "Loading Cohere encoder and decoder concurrently")
        let sharedMetalDevice = MTLCreateSystemDefaultDevice()
        let sharedMetalQueue = sharedMetalDevice?.makeCommandQueue()

        async let vocabTask: [Int: String] = Task.detached(priority: .userInitiated) {
            try Self.loadVocabulary(vocabDir: vocabDir)
        }.value
        async let nativeEncoderTask: NativeMetalCohereEncoder? = Task.detached(priority: .userInitiated) {
            NativeMetalCohereEncoder.load(
                from: encoderURL,
                device: sharedMetalDevice,
                commandQueue: sharedMetalQueue
            )
        }.value
        async let nativeDecoderTask: NativeMetalCohereDecoder? = Task.detached(priority: .userInitiated) {
            guard decoderVariant == .v3 else { return nil }
            return NativeMetalCohereDecoder.load(
                from: decoderURL,
                device: sharedMetalDevice,
                commandQueue: sharedMetalQueue
            )
        }.value

        let nativeEncoder = await nativeEncoderTask
        let nativeDecoder = await nativeDecoderTask

        // Fast path: both encoder and decoder loaded natively on Metal (zero CoreML compilation/load).
        if let nativeEncoder, let nativeDecoder {
            let vocab = try await vocabTask
            pipelineLogger.info("Loaded native Metal W8A16 Cohere encoder + FP16 decoder")
            return LoadedModels(
                encoder: nil,
                nativeEncoder: nativeEncoder,
                decoder: nil,
                nativeDecoder: nativeDecoder,
                vocabulary: vocab,
                decoderVariant: decoderVariant,
                cacheLength: NativeMetalCohereDecoder.maxSelfLen,
                cacheDataType: .float16,
                encoderComputeUnits: units.encoder,
                decoderComputeUnits: units.decoder)
        }

        // Fallback: load whichever model(s) did not load natively via CoreML.
        let encoder: MLModel?
        if nativeEncoder != nil {
            encoder = nil
        } else {
            encoder = try await MLModel.load(contentsOf: encoderURL, configuration: encoderConfig)
        }

        if let nativeDecoder {
            let vocab = try await vocabTask
            pipelineLogger.info("Loaded native Metal FP16 Cohere decoder (256-slot KV cache)")
            return LoadedModels(
                encoder: encoder,
                nativeEncoder: nativeEncoder,
                decoder: nil,
                nativeDecoder: nativeDecoder,
                vocabulary: vocab,
                decoderVariant: decoderVariant,
                cacheLength: NativeMetalCohereDecoder.maxSelfLen,
                cacheDataType: .float16,
                encoderComputeUnits: units.encoder,
                decoderComputeUnits: units.decoder)
        }

        let decoder = try await MLModel.load(contentsOf: decoderURL, configuration: decoderConfig)
        let vocab = try await vocabTask

        let cacheLength = try Self.probeCacheLength(
            decoder: decoder, variant: decoderVariant, path: decoderURL.path)
        let cacheDataType =
            decoder.modelDescription.inputDescriptionsByName["k_cache_0"]?
            .multiArrayConstraint?.dataType ?? .float16
        pipelineLogger.info("Decoder \(decoderVariant): \(cacheLength)-slot KV cache")

        return LoadedModels(
            encoder: encoder,
            nativeEncoder: nativeEncoder,
            decoder: decoder,
            nativeDecoder: nil,
            vocabulary: vocab,
            decoderVariant: decoderVariant,
            cacheLength: cacheLength,
            cacheDataType: cacheDataType,
            encoderComputeUnits: units.encoder,
            decoderComputeUnits: units.decoder)
    }

    /// Per-model compute units for `loadModels`: the per-model value wins,
    /// then the shared value, then the model's default.
    static func resolveComputeUnits(
        shared: MLComputeUnits?, encoder: MLComputeUnits?, decoder: MLComputeUnits?
    ) -> (encoder: MLComputeUnits, decoder: MLComputeUnits) {
        return (
            encoder: encoder ?? shared ?? defaultEncoderComputeUnits,
            decoder: decoder ?? shared ?? defaultDecoderComputeUnits
        )
    }

    /// Log label for a compute-unit choice.
    public static func describe(_ units: MLComputeUnits) -> String {
        switch units {
        case .cpuOnly: return "cpu-only"
        case .cpuAndGPU: return "cpu-gpu"
        case .cpuAndNeuralEngine: return "cpu-ane"
        case .all: return "all"
        @unknown default: return "unknown"
        }
    }

    /// Read the KV-cache length from the decoder's `k_cache_0` input shape
    /// (`[1, heads, slots, headDim]`) instead of assuming a constant, so the
    /// 108-slot and 256-slot exports load through the same path. Static
    /// variants must declare a matching `[1, 1, 1, slots]` `attention_mask`.
    static func probeCacheLength(
        decoder: MLModel, variant: DecoderVariant, path: String
    ) throws -> Int {
        let inputs = decoder.modelDescription.inputDescriptionsByName
        guard let kDesc = inputs["k_cache_0"], kDesc.type == .multiArray,
            let kConstraint = kDesc.multiArrayConstraint, kConstraint.shape.count == 4
        else {
            throw CohereAsrError.decodingFailed(
                "Decoder at \(path) is not cache-external (missing rank-4 k_cache_0).")
        }
        let slots = Self.maxExtent(of: kConstraint, dimension: 2)
        guard slots > 0 else {
            throw CohereAsrError.decodingFailed(
                "Decoder at \(path) declares an empty KV cache (k_cache_0 shape \(kConstraint.shape)).")
        }
        if variant.usesStaticSelfMask {
            guard let mDesc = inputs["attention_mask"], mDesc.type == .multiArray,
                let mConstraint = mDesc.multiArrayConstraint, !mConstraint.shape.isEmpty,
                Self.maxExtent(of: mConstraint, dimension: mConstraint.shape.count - 1) == slots
            else {
                throw CohereAsrError.decodingFailed(
                    "Decoder at \(path): static attention_mask length does not match the "
                        + "\(slots)-slot KV cache (variant \(variant)).")
            }
        }
        return slots
    }

    /// Largest size an input can take along `dimension`: the declared size for
    /// a fixed shape, the upper bound of a range, or the widest enumerated
    /// shape. The shipped exports are fixed-shape; the fallback keeps a
    /// flexible export from reporting its (small) default shape as capacity.
    static func maxExtent(of constraint: MLMultiArrayConstraint, dimension: Int) -> Int {
        return maxExtent(
            shape: constraint.shape,
            shapeConstraint: constraint.shapeConstraint,
            dimension: dimension)
    }

    static func maxExtent(
        shape: [NSNumber], shapeConstraint: MLMultiArrayShapeConstraint?, dimension: Int
    ) -> Int {
        guard dimension >= 0, dimension < shape.count else { return 0 }
        guard let shapeConstraint else { return shape[dimension].intValue }
        switch shapeConstraint.type {
        case .range:
            let ranges = shapeConstraint.sizeRangeForDimension
            guard dimension < ranges.count else { return shape[dimension].intValue }
            let range = ranges[dimension].rangeValue
            return range.location + range.length - 1
        case .enumerated:
            let widest = shapeConstraint.enumeratedShapes.compactMap { shape -> Int? in
                dimension < shape.count ? shape[dimension].intValue : nil
            }.max()
            return widest ?? shape[dimension].intValue
        case .unspecified:
            return shape[dimension].intValue
        @unknown default:
            return shape[dimension].intValue
        }
    }

    private static func loadVocabulary(vocabDir: URL) throws -> [Int: String] {
        let vocabURL = vocabDir.appendingPathComponent("vocab.json")
        let data = try Data(contentsOf: vocabURL)
        let json = try JSONSerialization.jsonObject(with: data)
        guard let dict = json as? [String: String] else {
            throw CohereAsrError.modelNotFound("Invalid vocab.json format")
        }
        var vocab: [Int: String] = [:]
        vocab.reserveCapacity(dict.count)
        for (key, value) in dict {
            if let tokenId = Int(key) { vocab[tokenId] = value }
        }
        pipelineLogger.info("Loaded vocabulary with \(vocab.count) tokens")
        return vocab
    }

    // MARK: Transcribe

    public struct TranscriptionResult: Sendable {
        public let text: String
        public let tokenIds: [Int]
        public let encoderSeconds: Double
        public let decoderSeconds: Double
        public let totalSeconds: Double
        /// Number of 35 s windows whose decode loop exhausted the token
        /// budget without emitting EOS. Non-zero means the tail of those
        /// windows was dropped; the budget is `maxNewTokens` or, by default,
        /// the decoder's cache length minus the prompt.
        public let cappedWindows: Int
    }

    /// Output-token budget for one window: the caller's `maxNewTokens` if
    /// given, otherwise everything the KV cache can hold. The decode loop
    /// runs at most `cacheLength` steps (one cache slot each); the last
    /// prompt step already yields the first output, so the prompt costs
    /// `promptCount - 1` steps and the capacity is `cacheLength - promptCount + 1`
    /// (99 with a 108-slot cache, 247 with 256). Either way the budget never
    /// exceeds the cache.
    static func resolveMaxNewTokens(
        requested: Int?, cacheLength: Int, promptCount: Int
    ) -> Int {
        let capacity = max(0, cacheLength - promptCount + 1)
        guard let requested = requested else { return capacity }
        return max(0, min(requested, capacity))
    }

    /// Decode steps needed to emit `maxNewTokens` outputs after a
    /// `promptCount`-token prompt, bounded by the cache. Outputs start at step
    /// `promptCount - 1`, so `steps - (promptCount - 1)` tokens come out.
    static func decodeStepCount(maxNewTokens: Int, promptCount: Int, cacheLength: Int) -> Int {
        return max(0, min(maxNewTokens + promptCount - 1, cacheLength))
    }

    /// Lightweight prewarm: pre-allocates GPU workspaces for the native Metal pipeline, or runs
    /// one encoder pass + single decoder step when using CoreML models to trigger lazy initialization.
    public func prewarm(models: LoadedModels) async throws {
        let encWS = try ensureEncoderWorkspace()
        if let nativeEncoder = models.nativeEncoder, let nativeDecoder = models.nativeDecoder {
            _ = try ensureNativeEncoderWorkspace(nativeEncoder)
            _ = try ensureNativeDecoderWorkspace(nativeDecoder)
            return
        }
        guard let coremlEncoder = models.encoder else { return }
        Self.zeroFill(encWS.melArray)
        encWS.featLenPtr[0] = 100
        let encOut = try await coremlEncoder.prediction(from: encWS.provider)
        guard let hidden = encOut.featureValue(for: "hidden_states")?.multiArrayValue else { return }
        if let nativeDecoder = models.nativeDecoder {
            let ws = try ensureNativeDecoderWorkspace(nativeDecoder)
            try nativeDecoder.prepareChunk(encoderHidden: hidden, validEncFrames: 13, workspace: ws)
            _ = try nativeDecoder.prefillPrompt([CohereAsrConfig.SpecialTokens.startToken], workspace: ws)
            return
        }
        guard let coremlDecoder = models.decoder else { return }
        _ = try decodeCacheExternal(
            encoderHidden: hidden,
            encoderValidFrames: 13,
            language: .english,
            maxNewTokens: 0,
            repetitionPenalty: 1.0,
            noRepeatNgram: 0,
            decoder: coremlDecoder,
            cacheLength: models.cacheLength,
            cacheDType: models.cacheDataType,
            useStaticSelfMask: models.decoderVariant.usesStaticSelfMask,
            singleStepWarmup: true
        )
    }

    public func transcribe(
        audio: [Float],
        models: LoadedModels,
        language: CohereAsrConfig.Language = .english,
        maxNewTokens: Int? = nil,
        repetitionPenalty: Float = 1.1,
        noRepeatNgram: Int = 3
    ) async throws -> TranscriptionResult {
        let total0 = CFAbsoluteTimeGetCurrent()

        // 1) Fast Accelerate mel directly into reusable [1, 128, 3500] MLMultiArray
        let enc0 = CFAbsoluteTimeGetCurrent()
        let encWS = try ensureEncoderWorkspace()
        let featureLength = melExtractor.computeInto(
            audio: audio, destination: encWS.melArray, workspace: encWS.melWorkspace
        )
        guard featureLength > 0 else {
            throw CohereAsrError.invalidInput("Audio too short to extract mel features")
        }

        let budget = Self.resolveMaxNewTokens(
            requested: maxNewTokens,
            cacheLength: models.cacheLength,
            promptCount: language.promptSequence.count)

        // Fast path: fully native Metal W8A16 dynamic-length Conformer encoder + FP16 decoder
        // with zero-copy GPU-to-GPU hidden state handoff.
        if let nativeEncoder = models.nativeEncoder, let nativeDecoder = models.nativeDecoder {
            let nativeEncWS = try ensureNativeEncoderWorkspace(nativeEncoder)
            let encoderValid = try nativeEncoder.encode(
                melArray: encWS.melArray,
                featureLength: featureLength,
                workspace: nativeEncWS,
                waitUntilCompleted: false
            )
            let encoderSecs = CFAbsoluteTimeGetCurrent() - enc0
            let dec0 = CFAbsoluteTimeGetCurrent()
            let decoded = try decodeNativeMetalGPU(
                encoderHiddenF16: nativeEncWS.hiddenOutF16,
                encoderValidFrames: encoderValid,
                language: language,
                maxNewTokens: budget,
                repetitionPenalty: repetitionPenalty,
                noRepeatNgram: noRepeatNgram,
                nativeDecoder: nativeDecoder,
                cacheLength: models.cacheLength
            )
            let decoderSecs = CFAbsoluteTimeGetCurrent() - dec0
            if decoded.hitCap {
                pipelineLogger.warning(
                    "Window hit the \(budget)-token decode cap without EOS "
                        + "(\(models.cacheLength)-slot cache); trailing speech in this window was dropped.")
            }
            let text = Self.convertTokensToText(decoded.tokens, vocabulary: models.vocabulary)
            return TranscriptionResult(
                text: text,
                tokenIds: decoded.tokens,
                encoderSeconds: encoderSecs,
                decoderSeconds: decoderSecs,
                totalSeconds: CFAbsoluteTimeGetCurrent() - total0,
                cappedWindows: decoded.hitCap ? 1 : 0)
        }

        guard let coremlEncoder = models.encoder else {
            throw CohereAsrError.encodingFailed("No Cohere encoder loaded")
        }
        let (encoderHidden, encoderValid) = try runEncoder(
            workspace: encWS, featureLength: featureLength, encoder: coremlEncoder)
        let encoderSecs = CFAbsoluteTimeGetCurrent() - enc0

        // 3) Zero-alloc decode
        let dec0 = CFAbsoluteTimeGetCurrent()
        let decoded: DecodeOutput
        if let nativeDecoder = models.nativeDecoder {
            decoded = try decodeNativeMetal(
                encoderHidden: encoderHidden,
                encoderValidFrames: encoderValid,
                language: language,
                maxNewTokens: budget,
                repetitionPenalty: repetitionPenalty,
                noRepeatNgram: noRepeatNgram,
                nativeDecoder: nativeDecoder,
                cacheLength: models.cacheLength
            )
        } else if let coremlDecoder = models.decoder {
            decoded = try decodeCacheExternal(
                encoderHidden: encoderHidden,
                encoderValidFrames: encoderValid,
                language: language,
                maxNewTokens: budget,
                repetitionPenalty: repetitionPenalty,
                noRepeatNgram: noRepeatNgram,
                decoder: coremlDecoder,
                cacheLength: models.cacheLength,
                cacheDType: models.cacheDataType,
                useStaticSelfMask: models.decoderVariant.usesStaticSelfMask)
        } else {
            throw CohereAsrError.decodingFailed("No Cohere decoder loaded")
        }
        let decoderSecs = CFAbsoluteTimeGetCurrent() - dec0
        if decoded.hitCap {
            pipelineLogger.warning(
                "Window hit the \(budget)-token decode cap without EOS "
                    + "(\(models.cacheLength)-slot cache); trailing speech in this window was dropped.")
        }

        // 4) Detokenize
        let text = Self.convertTokensToText(decoded.tokens, vocabulary: models.vocabulary)

        return TranscriptionResult(
            text: text,
            tokenIds: decoded.tokens,
            encoderSeconds: encoderSecs,
            decoderSeconds: decoderSecs,
            totalSeconds: CFAbsoluteTimeGetCurrent() - total0,
            cappedWindows: decoded.hitCap ? 1 : 0)
    }

    // MARK: Long-form (sliding-window over the 35 s single-chunk encoder)

    /// Transcribe arbitrary-length audio by sliding the existing 35 s encoder
    /// window with a 5 s overlap and merging adjacent chunks via token-level
    /// longest-common-substring.
    ///
    /// Audio ≤ `CohereAsrConfig.maxAudioSeconds` short-circuits to the
    /// single-chunk `transcribe()` path and is byte-identical to it. Longer
    /// audio is split at `chunkHopSeconds = maxAudioSeconds − chunkOverlapSeconds`
    /// hops; chunk windows of `maxAudioSeconds` are decoded independently and
    /// stitched. Encoder/decoder/total seconds are summed across chunks.
    ///
    /// Mirrors the upstream Python pipeline's `overlap_chunk_second: 5`. No
    /// model changes — the encoder still sees a fixed `[1, 128, 3500]` mel and
    /// the decoder cache is reset per chunk.
    ///
    /// Languages written without spaces (Japanese, Chinese) take a different
    /// path: the audio is cut into non-overlapping chunks of at most
    /// `pauseChunkSeconds` that start and end at pauses, and the chunk texts
    /// are joined. The sliding window loses whole sentences there (#1140).
    public func transcribeLong(
        audio: [Float],
        models: LoadedModels,
        language: CohereAsrConfig.Language = .english,
        maxNewTokens: Int? = nil,
        repetitionPenalty: Float = 1.1,
        noRepeatNgram: Int = 3
    ) async throws -> TranscriptionResult {
        let total0 = CFAbsoluteTimeGetCurrent()

        let sr = CohereAsrConfig.sampleRate
        let chunkSamples = Int(CohereAsrConfig.maxAudioSeconds) * sr
        let hopSamples = Int(CohereAsrConfig.chunkHopSeconds) * sr

        // Short audio: pass through unchanged.
        if audio.count <= chunkSamples {
            return try await transcribe(
                audio: audio,
                models: models,
                language: language,
                maxNewTokens: maxNewTokens,
                repetitionPenalty: repetitionPenalty,
                noRepeatNgram: noRepeatNgram)
        }

        if language.writesWithoutSpaces {
            return try await transcribePauseChunks(
                audio: audio,
                models: models,
                language: language,
                maxNewTokens: maxNewTokens,
                repetitionPenalty: repetitionPenalty,
                noRepeatNgram: noRepeatNgram,
                startTime: total0)
        }

        // Build window ranges up front so we can pipeline mel+encoder (ANE) for window k+1
        // concurrently while window k decodes (GPU/CPU).
        var ranges: [Range<Int>] = []
        var start = 0
        var chunkIndex = 0
        while start < audio.count {
            let end = min(start + chunkSamples, audio.count)
            if chunkIndex > 0, (end - start) <= (chunkSamples - hopSamples) {
                break
            }
            ranges.append(start..<end)
            chunkIndex += 1
            if end >= audio.count { break }
            start += hopSamples
        }

        guard !ranges.isEmpty else {
            return TranscriptionResult(
                text: "", tokenIds: [], encoderSeconds: 0, decoderSeconds: 0,
                totalSeconds: CFAbsoluteTimeGetCurrent() - total0, cappedWindows: 0
            )
        }

        let budget = Self.resolveMaxNewTokens(
            requested: maxNewTokens,
            cacheLength: models.cacheLength,
            promptCount: language.promptSequence.count
        )
        let fastMel = melExtractor.fastMel
        let encWS = try ensureEncoderWorkspace()

        // Fast path: fully native Metal dynamic-length encoder + decoder per sliding window.
        if let nativeEncoder = models.nativeEncoder, let nativeDecoder = models.nativeDecoder {
            let nativeEncWS = try ensureNativeEncoderWorkspace(nativeEncoder)
            var mergedTokens: [Int] = []
            var encoderSecs: Double = 0
            var decoderSecs: Double = 0
            var cappedWindows = 0

            for range in ranges {
                let enc0 = CFAbsoluteTimeGetCurrent()
                let sliceCount = range.count
                let featureLength = audio.withUnsafeBufferPointer { buf in
                    let sub = UnsafeBufferPointer(start: buf.baseAddress! + range.lowerBound, count: sliceCount)
                    return fastMel.computeInto(
                        audio: sub,
                        validCount: sliceCount,
                        windowSamples: 3_500 * 160,
                        destination: encWS.melArray,
                        workspace: encWS.melWorkspace
                    )
                }
                guard featureLength > 0 else { continue }
                let validFrames = try nativeEncoder.encode(
                    melArray: encWS.melArray,
                    featureLength: featureLength,
                    workspace: nativeEncWS,
                    waitUntilCompleted: false
                )
                encoderSecs += CFAbsoluteTimeGetCurrent() - enc0

                let dec0 = CFAbsoluteTimeGetCurrent()
                let decoded = try decodeNativeMetalGPU(
                    encoderHiddenF16: nativeEncWS.hiddenOutF16,
                    encoderValidFrames: validFrames,
                    language: language,
                    maxNewTokens: budget,
                    repetitionPenalty: repetitionPenalty,
                    noRepeatNgram: noRepeatNgram,
                    nativeDecoder: nativeDecoder,
                    cacheLength: models.cacheLength
                )
                decoderSecs += CFAbsoluteTimeGetCurrent() - dec0
                if decoded.hitCap { cappedWindows += 1 }
                mergedTokens = Self.mergeTokenStreams(prefix: mergedTokens, suffix: decoded.tokens)
            }

            let text = Self.convertTokensToText(mergedTokens, vocabulary: models.vocabulary)
            return TranscriptionResult(
                text: text,
                tokenIds: mergedTokens,
                encoderSeconds: encoderSecs,
                decoderSeconds: decoderSecs,
                totalSeconds: CFAbsoluteTimeGetCurrent() - total0,
                cappedWindows: cappedWindows
            )
        }

        guard let coremlEncoder = models.encoder else {
            throw CohereAsrError.encodingFailed("No Cohere encoder loaded")
        }
        nonisolated(unsafe) let encoderModel = coremlEncoder

        struct EncodedChunk: @unchecked Sendable {
            let hidden: MLMultiArray
            let validFrames: Int
            let encoderSeconds: Double
        }

        func spawnEncode(_ range: Range<Int>) -> Task<EncodedChunk, Error> {
            Task.detached(priority: .userInitiated) {
                let enc0 = CFAbsoluteTimeGetCurrent()
                let sliceCount = range.count
                let featureLength = audio.withUnsafeBufferPointer { buf in
                    let sub = UnsafeBufferPointer(start: buf.baseAddress! + range.lowerBound, count: sliceCount)
                    return fastMel.computeInto(
                        audio: sub,
                        validCount: sliceCount,
                        windowSamples: 3_500 * 160,
                        destination: encWS.melArray,
                        workspace: encWS.melWorkspace
                    )
                }
                guard featureLength > 0 else {
                    throw CohereAsrError.invalidInput("Audio too short to extract mel features")
                }
                encWS.featLenPtr[0] = Int32(featureLength)
                let out = try await encoderModel.prediction(from: encWS.provider)
                guard let hidden = out.featureValue(for: "hidden_states")?.multiArrayValue else {
                    throw CohereAsrError.encodingFailed("Encoder output missing 'hidden_states'")
                }
                let encoderSeqLen = hidden.shape[1].intValue
                let encoderValid = Self.encoderValidFrames(
                    featureLength: featureLength, encoderSeqLen: encoderSeqLen
                )
                return EncodedChunk(
                    hidden: hidden,
                    validFrames: encoderValid,
                    encoderSeconds: CFAbsoluteTimeGetCurrent() - enc0
                )
            }
        }

        var mergedTokens: [Int] = []
        var encoderSecs: Double = 0
        var decoderSecs: Double = 0
        var cappedWindows = 0

        var pendingEncode: Task<EncodedChunk, Error>? = spawnEncode(ranges[0])

        for i in 0..<ranges.count {
            guard let currentTask = pendingEncode else { break }
            let encoded = try await currentTask.value
            // Overlap next chunk's mel+encoder (ANE) with this chunk's decoder (GPU/CPU).
            pendingEncode = (i + 1 < ranges.count) ? spawnEncode(ranges[i + 1]) : nil

            let dec0 = CFAbsoluteTimeGetCurrent()
            let decoded: DecodeOutput
            if let nativeDecoder = models.nativeDecoder {
                decoded = try decodeNativeMetal(
                    encoderHidden: encoded.hidden,
                    encoderValidFrames: encoded.validFrames,
                    language: language,
                    maxNewTokens: budget,
                    repetitionPenalty: repetitionPenalty,
                    noRepeatNgram: noRepeatNgram,
                    nativeDecoder: nativeDecoder,
                    cacheLength: models.cacheLength
                )
            } else if let coremlDecoder = models.decoder {
                decoded = try decodeCacheExternal(
                    encoderHidden: encoded.hidden,
                    encoderValidFrames: encoded.validFrames,
                    language: language,
                    maxNewTokens: budget,
                    repetitionPenalty: repetitionPenalty,
                    noRepeatNgram: noRepeatNgram,
                    decoder: coremlDecoder,
                    cacheLength: models.cacheLength,
                    cacheDType: models.cacheDataType,
                    useStaticSelfMask: models.decoderVariant.usesStaticSelfMask
                )
            } else {
                throw CohereAsrError.decodingFailed("No Cohere decoder loaded")
            }
            let decElapsed = CFAbsoluteTimeGetCurrent() - dec0

            encoderSecs += encoded.encoderSeconds
            decoderSecs += decElapsed
            if decoded.hitCap { cappedWindows += 1 }
            let range = ranges[i]
            pipelineLogger.debug(
                "Window \(i) [\(range.lowerBound / sr)s, \(range.upperBound / sr)s): \(decoded.tokens.count) tokens, "
                    + "encoder \(String(format: "%.2f", encoded.encoderSeconds))s, "
                    + "decoder \(String(format: "%.2f", decElapsed))s"
                    + (decoded.hitCap ? ", hit cap" : ""))

            mergedTokens = Self.mergeTokenStreams(prefix: mergedTokens, suffix: decoded.tokens)
        }

        let text = Self.convertTokensToText(mergedTokens, vocabulary: models.vocabulary)
        return TranscriptionResult(
            text: text,
            tokenIds: mergedTokens,
            encoderSeconds: encoderSecs,
            decoderSeconds: decoderSecs,
            totalSeconds: CFAbsoluteTimeGetCurrent() - total0,
            cappedWindows: cappedWindows)
    }

    /// Long-form path for languages written without spaces: decode
    /// non-overlapping chunks that start and end at pauses, and join their
    /// texts with no separator.
    ///
    /// The 35 s sliding window loses whole sentences of Japanese read speech:
    /// a window that starts a few seconds into an utterance makes the decoder
    /// skip ahead to a later sentence and stop, and windows holding several
    /// sentences drop some. Upstream PyTorch does the same on those windows.
    /// Chunks of at most `pauseChunkSeconds` cut at the quietest point of the
    /// `pauseSearchSeconds` before that limit keep almost every sentence (#1140).
    private func transcribePauseChunks(
        audio: [Float],
        models: LoadedModels,
        language: CohereAsrConfig.Language,
        maxNewTokens: Int?,
        repetitionPenalty: Float,
        noRepeatNgram: Int,
        startTime: CFAbsoluteTime
    ) async throws -> TranscriptionResult {
        let sr = CohereAsrConfig.sampleRate
        let chunks = Self.pauseAlignedChunks(
            audio,
            maxChunkSamples: Int(CohereAsrConfig.pauseChunkSeconds * Float(sr)),
            searchSamples: Int(CohereAsrConfig.pauseSearchSeconds * Float(sr)),
            windowSamples: CohereAsrConfig.pauseEnergyWindowSamples)

        var tokens: [Int] = []
        var texts: [String] = []
        var encoderSecs: Double = 0
        var decoderSecs: Double = 0
        var cappedWindows = 0
        for (index, range) in chunks.enumerated() {
            let result = try await transcribe(
                audio: Array(audio[range]),
                models: models,
                language: language,
                maxNewTokens: maxNewTokens,
                repetitionPenalty: repetitionPenalty,
                noRepeatNgram: noRepeatNgram)

            encoderSecs += result.encoderSeconds
            decoderSecs += result.decoderSeconds
            cappedWindows += result.cappedWindows
            pipelineLogger.debug(
                "Chunk \(index) [\(String(format: "%.2f", Double(range.lowerBound) / Double(sr)))s, "
                    + "\(String(format: "%.2f", Double(range.upperBound) / Double(sr)))s): "
                    + "\(result.tokenIds.count) tokens"
                    + (result.cappedWindows > 0 ? ", hit cap" : ""))

            tokens += result.tokenIds
            let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { texts.append(text) }
        }

        return TranscriptionResult(
            text: texts.joined(),
            tokenIds: tokens,
            encoderSeconds: encoderSecs,
            decoderSeconds: decoderSecs,
            totalSeconds: CFAbsoluteTimeGetCurrent() - startTime,
            cappedWindows: cappedWindows)
    }

    /// Cut `audio` into contiguous, non-overlapping chunks of at most
    /// `maxChunkSamples`, each ending at a pause.
    ///
    /// Port of upstream `split_audio_chunks_energy` with configurable lengths:
    /// from each chunk start, the cut goes at the start of the
    /// `windowSamples`-long window with the least energy among those stepped
    /// through the `searchSamples` before the chunk limit. Audio that fits in
    /// one chunk is returned whole.
    static func pauseAlignedChunks(
        _ audio: [Float],
        maxChunkSamples: Int,
        searchSamples: Int,
        windowSamples: Int
    ) -> [Range<Int>] {
        guard audio.count > maxChunkSamples, maxChunkSamples > 0 else {
            return audio.isEmpty ? [] : [0..<audio.count]
        }

        var chunks: [Range<Int>] = []
        var start = 0
        while start < audio.count {
            let limit = start + maxChunkSamples
            if limit >= audio.count {
                chunks.append(start..<audio.count)
                break
            }
            let cut = quietestWindowStart(
                audio, from: max(start, limit - searchSamples), to: limit, windowSamples: windowSamples)
            // A cut at the chunk start would never advance.
            let end = max(start + 1, cut)
            chunks.append(start..<end)
            start = end
        }
        return chunks
    }

    /// Start of the lowest-energy `windowSamples` window stepped through
    /// `[from, to)`; the midpoint when the range is shorter than one window.
    static func quietestWindowStart(
        _ audio: [Float], from: Int, to: Int, windowSamples: Int
    ) -> Int {
        guard to - from > windowSamples, windowSamples > 0 else { return (from + to) / 2 }
        var quietest = from
        var lowest = Float.infinity
        audio.withUnsafeBufferPointer { samples in
            var offset = from
            while offset + windowSamples < to {
                var energy: Float = 0
                vDSP_svesq(samples.baseAddress! + offset, 1, &energy, vDSP_Length(windowSamples))
                if energy < lowest {
                    lowest = energy
                    quietest = offset
                }
                offset += windowSamples
            }
        }
        return quietest
    }

    /// Merge two adjacent chunk token streams using longest-common-substring.
    ///
    /// Both chunks transcribe ~5 s of identical audio at their seam, so their
    /// token IDs share a common run near the prefix's tail / the suffix's
    /// head. We search a bounded window (`windowTokens` tokens at the
    /// boundary) for the longest common substring of length ≥ `minMatch`. On
    /// a hit the seam is cut at the end of the matched run: the prefix is
    /// kept up to and including the run, the suffix from just after it. Both
    /// sides' copies of the overlap audio beyond the run are therefore
    /// dropped exactly once — keeping the whole prefix would emit the audio
    /// after the run twice (once per window). On a miss we concatenate
    /// plainly — better to duplicate a few tokens than to lose content.
    ///
    /// Ties between equally long runs go to the one closest to the prefix's
    /// end, so a phrase repeated inside the prefix window does not cut the
    /// seam early and drop the text between its two occurrences.
    ///
    /// For a genuine seam the prefix tokens after the run plus the suffix
    /// tokens up to the run's end together cover the overlap audio once, so
    /// their sum is about the overlap's token count (~30 for dense speech). A
    /// match whose cut would drop more than `windowTokens` tokens in total is
    /// a chance repeat of a common phrase, not the seam, and is ignored.
    static func mergeTokenStreams(
        prefix: [Int],
        suffix: [Int],
        windowTokens: Int = 48,
        minMatch: Int = 4
    ) -> [Int] {
        if prefix.isEmpty { return suffix }
        if suffix.isEmpty { return prefix }

        let pTail = Array(prefix.suffix(windowTokens))
        let sHead = Array(suffix.prefix(windowTokens))
        let m = pTail.count
        let n = sHead.count
        if m == 0 || n == 0 { return prefix + suffix }

        // Classic LCS-substring DP (O(m·n), m,n ≤ windowTokens).
        var dp = [Int](repeating: 0, count: n + 1)
        var bestLen = 0
        var bestPEnd = 0  // index in pTail (exclusive) where the match ends
        var bestSEnd = 0  // index in sHead (exclusive) where the match ends
        for i in 1...m {
            var prev = 0
            for j in 1...n {
                let temp = dp[j]
                if pTail[i - 1] == sHead[j - 1] {
                    dp[j] = prev + 1
                    // Ties go to the later prefix position (larger i); for the
                    // same prefix position the earliest suffix position wins.
                    if dp[j] > bestLen || (dp[j] == bestLen && i > bestPEnd) {
                        bestLen = dp[j]
                        bestPEnd = i
                        bestSEnd = j
                    }
                } else {
                    dp[j] = 0
                }
                prev = temp
            }
        }

        guard bestLen >= minMatch else { return prefix + suffix }
        let prefixDrop = m - bestPEnd
        guard prefixDrop + bestSEnd <= windowTokens else { return prefix + suffix }

        // Cut both streams at the end of the matched run.
        return Array(prefix.prefix(prefix.count - prefixDrop)) + Array(suffix.dropFirst(bestSEnd))
    }

    // MARK: Encoder & Reusable Workspaces

    private final class EncoderFeatureProvider: MLFeatureProvider {
        let featureNames: Set<String> = ["input_features", "feature_length"]
        let melValue: MLFeatureValue
        let lenValue: MLFeatureValue

        init(mel: MLMultiArray, featLen: MLMultiArray) {
            self.melValue = MLFeatureValue(multiArray: mel)
            self.lenValue = MLFeatureValue(multiArray: featLen)
        }

        func featureValue(for featureName: String) -> MLFeatureValue? {
            switch featureName {
            case "input_features": return melValue
            case "feature_length": return lenValue
            default: return nil
            }
        }
    }

    private final class EncoderWorkspace: @unchecked Sendable {
        let melWorkspace: FastMelSpectrogram.Workspace
        let melArray: MLMultiArray
        let featLenArray: MLMultiArray
        let featLenPtr: UnsafeMutablePointer<Int32>
        let provider: EncoderFeatureProvider

        init(fastMel: FastMelSpectrogram) throws {
            let nMels = CohereAsrConfig.numMelBins
            let nFrames = 3_500
            self.melWorkspace = fastMel.makeWorkspace(maxFrames: nFrames)
            self.melArray = try MLMultiArray(
                shape: [1, NSNumber(value: nMels), NSNumber(value: nFrames)], dataType: .float32)
            self.featLenArray = try MLMultiArray(shape: [1], dataType: .int32)
            self.featLenPtr = featLenArray.dataPointer.bindMemory(to: Int32.self, capacity: 1)
            self.provider = EncoderFeatureProvider(mel: melArray, featLen: featLenArray)
        }
    }

    private final class DecoderFeatureProvider: MLFeatureProvider {
        let featureNames: Set<String>
        let inputId: MLFeatureValue
        let positionId: MLFeatureValue
        var encoderHidden: MLFeatureValue
        let crossMask: MLFeatureValue
        var selfMask: MLFeatureValue
        var kvValues: [String: MLFeatureValue]

        init(
            inputId: MLMultiArray,
            positionId: MLMultiArray,
            encoderHidden: MLMultiArray,
            crossMask: MLMultiArray,
            selfMask: MLMultiArray,
            kCaches: [MLMultiArray],
            vCaches: [MLMultiArray]
        ) {
            self.inputId = MLFeatureValue(multiArray: inputId)
            self.positionId = MLFeatureValue(multiArray: positionId)
            self.encoderHidden = MLFeatureValue(multiArray: encoderHidden)
            self.crossMask = MLFeatureValue(multiArray: crossMask)
            self.selfMask = MLFeatureValue(multiArray: selfMask)
            var kv: [String: MLFeatureValue] = [:]
            var names: Set<String> = [
                "input_id", "position_id", "encoder_hidden_states", "cross_attention_mask", "attention_mask",
            ]
            for i in 0..<kCaches.count {
                let kName = "k_cache_\(i)"
                let vName = "v_cache_\(i)"
                kv[kName] = MLFeatureValue(multiArray: kCaches[i])
                kv[vName] = MLFeatureValue(multiArray: vCaches[i])
                names.insert(kName)
                names.insert(vName)
            }
            self.kvValues = kv
            self.featureNames = names
        }

        func featureValue(for featureName: String) -> MLFeatureValue? {
            switch featureName {
            case "input_id": return inputId
            case "position_id": return positionId
            case "encoder_hidden_states": return encoderHidden
            case "cross_attention_mask": return crossMask
            case "attention_mask": return selfMask
            default: return kvValues[featureName]
            }
        }
    }

    /// Pre-allocated ping-pong KV-cache banks and input/output buffers so the autoregressive
    /// decode loop performs zero CoreML tensor allocations per token step.
    private final class DecoderWorkspace {
        let cacheLength: Int
        let cacheDType: MLMultiArrayDataType
        let encoderSeqLen: Int
        let vocabSize: Int
        let logitsDType: MLMultiArrayDataType

        let inputId: MLMultiArray
        let inputIdPtr: UnsafeMutablePointer<Int32>
        let positionId: MLMultiArray
        let positionIdPtr: UnsafeMutablePointer<Int32>
        let crossMask: MLMultiArray
        let selfMask: MLMultiArray
        let logitsBacking: MLMultiArray

        let kBankA: [MLMultiArray]
        let vBankA: [MLMultiArray]
        let kBankB: [MLMultiArray]
        let vBankB: [MLMultiArray]

        let providerA: DecoderFeatureProvider
        let providerB: DecoderFeatureProvider
        let optionsWriteToB: MLPredictionOptions
        let optionsWriteToA: MLPredictionOptions

        var logitScratch: [Float]
        var seenTokens: [Bool]
        var seenTokenList: [Int] = []
        var needsKVRebind: Bool = false

        init(
            decoder: MLModel,
            encoderHidden: MLMultiArray,
            cacheLength: Int,
            cacheDType: MLMultiArrayDataType
        ) throws {
            self.cacheLength = cacheLength
            self.cacheDType = cacheDType
            self.encoderSeqLen = encoderHidden.shape[1].intValue

            let logitsDesc = decoder.modelDescription.outputDescriptionsByName["logits"]?.multiArrayConstraint
            let logitsShape = logitsDesc?.shape ?? [1, 16_384]
            self.logitsDType = logitsDesc?.dataType ?? .float32
            self.vocabSize = logitsShape.last?.intValue ?? 16_384

            self.inputId = try MLMultiArray(shape: [1, 1], dataType: .int32)
            self.inputIdPtr = inputId.dataPointer.bindMemory(to: Int32.self, capacity: 1)
            self.positionId = try MLMultiArray(shape: [1, 1], dataType: .int32)
            self.positionIdPtr = positionId.dataPointer.bindMemory(to: Int32.self, capacity: 1)
            self.crossMask = try MLMultiArray(
                shape: [1, 1, 1, NSNumber(value: encoderSeqLen)], dataType: cacheDType)
            self.selfMask = try MLMultiArray(
                shape: [1, 1, 1, NSNumber(value: cacheLength)], dataType: cacheDType)
            self.logitsBacking = try MLMultiArray(shape: logitsShape, dataType: logitsDType)

            let cacheShape: [NSNumber] = [
                1,
                NSNumber(value: CohereAsrConfig.numDecoderHeads),
                NSNumber(value: cacheLength),
                NSNumber(value: CohereAsrConfig.headDim),
            ]
            var kA: [MLMultiArray] = []
            var vA: [MLMultiArray] = []
            var kB: [MLMultiArray] = []
            var vB: [MLMultiArray] = []
            var backingsB: [String: Any] = ["logits": logitsBacking]
            var backingsA: [String: Any] = ["logits": logitsBacking]

            for i in 0..<CohereAsrConfig.numDecoderLayers {
                let ka = try MLMultiArray(shape: cacheShape, dataType: cacheDType)
                let va = try MLMultiArray(shape: cacheShape, dataType: cacheDType)
                let kb = try MLMultiArray(shape: cacheShape, dataType: cacheDType)
                let vb = try MLMultiArray(shape: cacheShape, dataType: cacheDType)
                kA.append(ka)
                vA.append(va)
                kB.append(kb)
                vB.append(vb)
                backingsB["k_cache_\(i)_out"] = kb
                backingsB["v_cache_\(i)_out"] = vb
                backingsA["k_cache_\(i)_out"] = ka
                backingsA["v_cache_\(i)_out"] = va
            }
            self.kBankA = kA
            self.vBankA = vA
            self.kBankB = kB
            self.vBankB = vB

            self.providerA = DecoderFeatureProvider(
                inputId: inputId, positionId: positionId, encoderHidden: encoderHidden,
                crossMask: crossMask, selfMask: selfMask, kCaches: kA, vCaches: vA)
            self.providerB = DecoderFeatureProvider(
                inputId: inputId, positionId: positionId, encoderHidden: encoderHidden,
                crossMask: crossMask, selfMask: selfMask, kCaches: kB, vCaches: vB)

            let optsB = MLPredictionOptions()
            optsB.outputBackings = backingsB
            let optsA = MLPredictionOptions()
            optsA.outputBackings = backingsA
            self.optionsWriteToB = optsB
            self.optionsWriteToA = optsA

            self.logitScratch = [Float](repeating: 0, count: vocabSize)
            self.seenTokens = [Bool](repeating: false, count: vocabSize)
            self.seenTokenList.reserveCapacity(cacheLength)
        }
    }

    private func ensureEncoderWorkspace() throws -> EncoderWorkspace {
        if let ws = encoderWorkspace { return ws }
        let ws = try EncoderWorkspace(fastMel: melExtractor.fastMel)
        encoderWorkspace = ws
        return ws
    }

    private func ensureDecoderWorkspace(
        decoder: MLModel,
        encoderHidden: MLMultiArray,
        cacheLength: Int,
        cacheDType: MLMultiArrayDataType
    ) throws -> DecoderWorkspace {
        let encSeqLen = encoderHidden.shape[1].intValue
        if let ws = decoderWorkspace,
            ws.cacheLength == cacheLength,
            ws.cacheDType == cacheDType,
            ws.encoderSeqLen == encSeqLen
        {
            return ws
        }
        let ws = try DecoderWorkspace(
            decoder: decoder, encoderHidden: encoderHidden, cacheLength: cacheLength, cacheDType: cacheDType)
        decoderWorkspace = ws
        return ws
    }

    private func runEncoder(
        workspace: EncoderWorkspace, featureLength: Int, encoder: MLModel
    ) throws -> (hidden: MLMultiArray, encoderValidFrames: Int) {
        workspace.featLenPtr[0] = Int32(featureLength)
        let out = try encoder.prediction(from: workspace.provider)
        guard let hidden = out.featureValue(for: "hidden_states")?.multiArrayValue else {
            throw CohereAsrError.encodingFailed("Encoder output missing 'hidden_states'")
        }
        let encoderSeqLen = hidden.shape[1].intValue
        let encoderValid = Self.encoderValidFrames(
            featureLength: featureLength, encoderSeqLen: encoderSeqLen)
        return (hidden, encoderValid)
    }

    /// ceil(feature_length * 438 / 3500), clamped to [1, encoderSeqLen].
    public static func encoderValidFrames(
        featureLength: Int, encoderSeqLen: Int,
        melFrames: Int = 3_500, encoderFrames: Int = 438
    ) -> Int {
        let raw = Int((Double(featureLength * encoderFrames) / Double(melFrames)).rounded(.up))
        return max(1, min(raw, encoderSeqLen))
    }

    // MARK: Decoder (zero-alloc ping-pong cache-external with corrected mask + penalties)

    private struct DecodeOutput {
        let tokens: [Int]
        /// The loop ran out of budget before the model emitted EOS.
        let hitCap: Bool
    }

    private func ensureNativeEncoderWorkspace(
        _ nativeEncoder: NativeMetalCohereEncoder
    ) throws -> NativeMetalCohereEncoder.Workspace {
        if let ws = nativeEncoderWorkspace { return ws }
        let ws = try nativeEncoder.makeWorkspace()
        nativeEncoderWorkspace = ws
        return ws
    }

    private func ensureNativeDecoderWorkspace(
        _ nativeDecoder: NativeMetalCohereDecoder
    ) throws -> NativeMetalCohereDecoder.Workspace {
        if let ws = nativeDecoderWorkspace { return ws }
        let ws = try nativeDecoder.makeWorkspace()
        nativeDecoderWorkspace = ws
        return ws
    }

    private func decodeNativeMetalGPU(
        encoderHiddenF16: MTLBuffer,
        encoderValidFrames: Int,
        language: CohereAsrConfig.Language,
        maxNewTokens: Int,
        repetitionPenalty: Float,
        noRepeatNgram: Int,
        nativeDecoder: NativeMetalCohereDecoder,
        cacheLength: Int
    ) throws -> DecodeOutput {
        let ws = try ensureNativeDecoderWorkspace(nativeDecoder)
        let prompt = language.promptSequence
        let effectiveMax = Self.decodeStepCount(
            maxNewTokens: maxNewTokens, promptCount: prompt.count, cacheLength: cacheLength)
        guard effectiveMax >= prompt.count else {
            return DecodeOutput(tokens: [], hitCap: false)
        }

        try nativeDecoder.prepareChunk(
            encoderHiddenF16: encoderHiddenF16,
            validEncFrames: encoderValidFrames,
            workspace: ws
        )
        return try runNativeMetalDecodeLoop(
            prompt: prompt,
            effectiveMax: effectiveMax,
            maxNewTokens: maxNewTokens,
            repetitionPenalty: repetitionPenalty,
            noRepeatNgram: noRepeatNgram,
            nativeDecoder: nativeDecoder,
            cacheLength: cacheLength,
            workspace: ws
        )
    }

    private func decodeNativeMetal(
        encoderHidden: MLMultiArray,
        encoderValidFrames: Int,
        language: CohereAsrConfig.Language,
        maxNewTokens: Int,
        repetitionPenalty: Float,
        noRepeatNgram: Int,
        nativeDecoder: NativeMetalCohereDecoder,
        cacheLength: Int
    ) throws -> DecodeOutput {
        let ws = try ensureNativeDecoderWorkspace(nativeDecoder)
        let prompt = language.promptSequence
        let effectiveMax = Self.decodeStepCount(
            maxNewTokens: maxNewTokens, promptCount: prompt.count, cacheLength: cacheLength)
        guard effectiveMax >= prompt.count else {
            return DecodeOutput(tokens: [], hitCap: false)
        }

        try nativeDecoder.prepareChunk(
            encoderHidden: encoderHidden,
            validEncFrames: encoderValidFrames,
            workspace: ws
        )
        return try runNativeMetalDecodeLoop(
            prompt: prompt,
            effectiveMax: effectiveMax,
            maxNewTokens: maxNewTokens,
            repetitionPenalty: repetitionPenalty,
            noRepeatNgram: noRepeatNgram,
            nativeDecoder: nativeDecoder,
            cacheLength: cacheLength,
            workspace: ws
        )
    }

    private func runNativeMetalDecodeLoop(
        prompt: [Int],
        effectiveMax: Int,
        maxNewTokens: Int,
        repetitionPenalty: Float,
        noRepeatNgram: Int,
        nativeDecoder: NativeMetalCohereDecoder,
        cacheLength: Int,
        workspace ws: NativeMetalCohereDecoder.Workspace
    ) throws -> DecodeOutput {

        // Reset incremental repetition-penalty & trigram tracking.
        let vocabSize = NativeMetalCohereDecoder.vocabSize
        for tok in ws.seenTokenList { ws.seenTokens[tok] = false }
        ws.seenTokenList.removeAll(keepingCapacity: true)
        var trigramForbidden: [UInt64: [Int]] = [:]

        var allTokens: [Int] = []
        allTokens.reserveCapacity(cacheLength)
        var outputTokens: [Int] = []
        outputTokens.reserveCapacity(maxNewTokens)
        var sawEos = false

        let promptLastIndex = prompt.count - 1
        for i in 0..<promptLastIndex {
            let tok = prompt[i]
            if tok >= 0 && tok < vocabSize && !ws.seenTokens[tok] {
                ws.seenTokens[tok] = true
                ws.seenTokenList.append(tok)
            }
            if noRepeatNgram == 3, allTokens.count >= 2 {
                let key = (UInt64(UInt32(bitPattern: Int32(allTokens[allTokens.count - 2]))) << 32)
                    | UInt64(UInt32(bitPattern: Int32(allTokens[allTokens.count - 1])))
                trigramForbidden[key, default: []].append(tok)
            }
            allTokens.append(tok)
        }

        // Run all prompt tokens in a single GPU submission; logits computed for promptLastIndex only.
        var logitsPtr = try nativeDecoder.prefillPrompt(prompt, workspace: ws)
        var currentToken = prompt[promptLastIndex]

        for step in promptLastIndex..<effectiveMax {
            if step > promptLastIndex {
                logitsPtr = try nativeDecoder.decodeStep(tokenId: currentToken, position: step, workspace: ws)
            }

            // Apply repetition penalty & no-repeat n-gram directly on shared Float32 logits buffer.
            let mutablePtr = UnsafeMutablePointer(mutating: logitsPtr)
            if repetitionPenalty != 1.0 {
                for t in ws.seenTokenList {
                    let v = mutablePtr[t]
                    mutablePtr[t] = (v >= 0) ? (v / repetitionPenalty) : (v * repetitionPenalty)
                }
            }
            if noRepeatNgram == 3, allTokens.count >= 2 {
                let key = (UInt64(UInt32(bitPattern: Int32(allTokens[allTokens.count - 2]))) << 32)
                    | UInt64(UInt32(bitPattern: Int32(allTokens[allTokens.count - 1])))
                if let forbidden = trigramForbidden[key] {
                    for t in forbidden where t >= 0 && t < vocabSize {
                        mutablePtr[t] = -1e9
                    }
                }
            } else if noRepeatNgram > 0 && noRepeatNgram != 3 {
                var tmp = Array(UnsafeBufferPointer(start: logitsPtr, count: vocabSize))
                Self.applyNoRepeatNgram(&tmp, history: allTokens, n: noRepeatNgram)
                tmp.withUnsafeBufferPointer { memcpy(mutablePtr, $0.baseAddress!, vocabSize * MemoryLayout<Float>.stride) }
            }

            var maxIdx: vDSP_Length = 0
            var maxVal: Float = 0
            vDSP_maxvi(mutablePtr, 1, &maxVal, &maxIdx, vDSP_Length(vocabSize))
            let nextToken = Int(maxIdx)

            if currentToken >= 0 && currentToken < vocabSize && !ws.seenTokens[currentToken] {
                ws.seenTokens[currentToken] = true
                ws.seenTokenList.append(currentToken)
            }
            if noRepeatNgram == 3, allTokens.count >= 2 {
                let key = (UInt64(UInt32(bitPattern: Int32(allTokens[allTokens.count - 2]))) << 32)
                    | UInt64(UInt32(bitPattern: Int32(allTokens[allTokens.count - 1])))
                trigramForbidden[key, default: []].append(currentToken)
            }
            allTokens.append(currentToken)

            if nextToken == CohereAsrConfig.SpecialTokens.eosToken {
                sawEos = true
                break
            }
            outputTokens.append(nextToken)
            currentToken = nextToken
        }

        return DecodeOutput(tokens: outputTokens, hitCap: !sawEos)
    }

    private func decodeCacheExternal(
        encoderHidden: MLMultiArray,
        encoderValidFrames: Int,
        language: CohereAsrConfig.Language,
        maxNewTokens: Int,
        repetitionPenalty: Float,
        noRepeatNgram: Int,
        decoder: MLModel,
        cacheLength: Int,
        cacheDType: MLMultiArrayDataType,
        useStaticSelfMask: Bool,
        singleStepWarmup: Bool = false
    ) throws -> DecodeOutput {
        let ws = try ensureDecoderWorkspace(
            decoder: decoder, encoderHidden: encoderHidden, cacheLength: cacheLength, cacheDType: cacheDType)

        // Zero Bank A (initial KV cache for step 0).
        if ws.needsKVRebind {
            for i in 0..<CohereAsrConfig.numDecoderLayers {
                ws.providerA.kvValues["k_cache_\(i)"] = MLFeatureValue(multiArray: ws.kBankA[i])
                ws.providerA.kvValues["v_cache_\(i)"] = MLFeatureValue(multiArray: ws.vBankA[i])
                ws.providerB.kvValues["k_cache_\(i)"] = MLFeatureValue(multiArray: ws.kBankB[i])
                ws.providerB.kvValues["v_cache_\(i)"] = MLFeatureValue(multiArray: ws.vBankB[i])
            }
            ws.needsKVRebind = false
        }
        for i in 0..<CohereAsrConfig.numDecoderLayers {
            Self.zeroFill(ws.kBankA[i])
            Self.zeroFill(ws.vBankA[i])
        }

        // Bind encoder hidden states & fill cross-attention mask in place.
        let encFeature = MLFeatureValue(multiArray: encoderHidden)
        ws.providerA.encoderHidden = encFeature
        ws.providerB.encoderHidden = encFeature
        Self.fillCrossAttentionMask(ws.crossMask, encoderSeqLen: ws.encoderSeqLen, encoderValid: encoderValidFrames)

        // Pre-fill static self-attention mask with -1e4; unmask slot `step` in O(1) each step.
        let invalidValue: Float = -1.0e4
        let invalidF16Bits: UInt16 = (cacheDType == .float16) ? Self.float16Bits(invalidValue) : 0
        if useStaticSelfMask {
            Self.fillConstant(ws.selfMask, floatValue: invalidValue, f16Bits: invalidF16Bits)
            let staticMaskVal = MLFeatureValue(multiArray: ws.selfMask)
            ws.providerA.selfMask = staticMaskVal
            ws.providerB.selfMask = staticMaskVal
        }

        // Reset incremental repetition-penalty tracking in O(seen).
        for tok in ws.seenTokenList { ws.seenTokens[tok] = false }
        ws.seenTokenList.removeAll(keepingCapacity: true)

        // Incremental trigram table (used when noRepeatNgram == 3).
        var trigramForbidden: [UInt64: [Int]] = [:]

        let prompt = language.promptSequence
        var allTokens: [Int] = []
        allTokens.reserveCapacity(cacheLength)
        var outputTokens: [Int] = []
        outputTokens.reserveCapacity(maxNewTokens)
        var currentToken = prompt[0]
        var sawEos = false
        let effectiveMax =
            singleStepWarmup
            ? 1
            : Self.decodeStepCount(maxNewTokens: maxNewTokens, promptCount: prompt.count, cacheLength: cacheLength)
        let vocabSize = ws.vocabSize
        let promptLastIndex = prompt.count - 1

        let selfMaskF32 =
            (useStaticSelfMask && cacheDType == .float32)
            ? ws.selfMask.dataPointer.bindMemory(to: Float.self, capacity: cacheLength) : nil
        let selfMaskF16 =
            (useStaticSelfMask && cacheDType == .float16)
            ? ws.selfMask.dataPointer.bindMemory(to: UInt16.self, capacity: cacheLength) : nil

        for step in 0..<effectiveMax {
            if step < prompt.count { currentToken = prompt[step] }

            ws.inputIdPtr[0] = Int32(currentToken)
            ws.positionIdPtr[0] = Int32(step)

            if useStaticSelfMask {
                if let ptr = selfMaskF32 {
                    ptr[step] = 0.0
                } else if let ptr = selfMaskF16 {
                    ptr[step] = 0
                } else {
                    ws.selfMask[[0, 0, 0, NSNumber(value: step)] as [NSNumber]] = 0
                }
            } else {
                let dynMask = try Self.buildSelfAttentionMask(
                    step: step, length: cacheLength, useStatic: false, dtype: cacheDType)
                let mv = MLFeatureValue(multiArray: dynMask)
                ws.providerA.selfMask = mv
                ws.providerB.selfMask = mv
            }

            // Ping-pong: even steps read Bank A -> write Bank B; odd steps read Bank B -> write Bank A.
            let useAAsInput = (step & 1) == 0
            let provider = useAAsInput ? ws.providerA : ws.providerB
            let options = useAAsInput ? ws.optionsWriteToB : ws.optionsWriteToA

            let out = try decoder.prediction(from: provider, options: options)

            // Verify CoreML wrote into our ping-pong output backing; if a backend ignored outputBackings,
            // fall back to forwarding the returned KV cache arrays into the next step's provider.
            let targetKBank = useAAsInput ? ws.kBankB : ws.kBankA
            let nextProvider = useAAsInput ? ws.providerB : ws.providerA
            if let k0Out = out.featureValue(for: "k_cache_0_out")?.multiArrayValue, k0Out !== targetKBank[0] {
                ws.needsKVRebind = true
                for i in 0..<CohereAsrConfig.numDecoderLayers {
                    if let ko = out.featureValue(for: "k_cache_\(i)_out"),
                        let vo = out.featureValue(for: "v_cache_\(i)_out")
                    {
                        nextProvider.kvValues["k_cache_\(i)"] = ko
                        nextProvider.kvValues["v_cache_\(i)"] = vo
                    }
                }
            }

            if singleStepWarmup {
                return DecodeOutput(tokens: [], hitCap: false)
            }

            // During prompt feeding (step < prompt.count - 1), the model's prediction is discarded;
            // skip logits copy, repetition penalty, n-gram blocking, and argmax completely.
            if step < promptLastIndex {
                if currentToken >= 0 && currentToken < vocabSize && !ws.seenTokens[currentToken] {
                    ws.seenTokens[currentToken] = true
                    ws.seenTokenList.append(currentToken)
                }
                if noRepeatNgram == 3, allTokens.count >= 2 {
                    let key = (UInt64(UInt32(bitPattern: Int32(allTokens[allTokens.count - 2]))) << 32)
                        | UInt64(UInt32(bitPattern: Int32(allTokens[allTokens.count - 1])))
                    trigramForbidden[key, default: []].append(currentToken)
                }
                allTokens.append(currentToken)
                currentToken = prompt[step + 1]
                continue
            }

            guard let logits = out.featureValue(for: "logits")?.multiArrayValue else {
                throw CohereAsrError.decodingFailed("Decoder output missing 'logits'")
            }

            let nextToken: Int
            if logits.dataType == .float32 {
                // Operate directly in place on the Float32 logits backing (zero copy, zero alloc).
                let ptr = logits.dataPointer.bindMemory(to: Float.self, capacity: vocabSize)
                if repetitionPenalty != 1.0 {
                    for t in ws.seenTokenList {
                        let v = ptr[t]
                        ptr[t] = (v >= 0) ? (v / repetitionPenalty) : (v * repetitionPenalty)
                    }
                }
                if noRepeatNgram == 3, allTokens.count >= 2 {
                    let key = (UInt64(UInt32(bitPattern: Int32(allTokens[allTokens.count - 2]))) << 32)
                        | UInt64(UInt32(bitPattern: Int32(allTokens[allTokens.count - 1])))
                    if let forbidden = trigramForbidden[key] {
                        for t in forbidden where t >= 0 && t < vocabSize {
                            ptr[t] = -1e9
                        }
                    }
                } else if noRepeatNgram > 0 && noRepeatNgram != 3 {
                    var tmp = Self.copyLogitsFloat32(logits)
                    Self.applyNoRepeatNgram(&tmp, history: allTokens, n: noRepeatNgram)
                    tmp.withUnsafeBufferPointer { memcpy(ptr, $0.baseAddress!, vocabSize * MemoryLayout<Float>.stride) }
                }
                var maxIdx: vDSP_Length = 0
                var maxVal: Float = 0
                vDSP_maxvi(ptr, 1, &maxVal, &maxIdx, vDSP_Length(vocabSize))
                nextToken = Int(maxIdx)
            } else {
                Self.copyLogitsFloat32(logits, into: &ws.logitScratch)
                if repetitionPenalty != 1.0 {
                    for t in ws.seenTokenList {
                        let v = ws.logitScratch[t]
                        ws.logitScratch[t] = (v >= 0) ? (v / repetitionPenalty) : (v * repetitionPenalty)
                    }
                }
                if noRepeatNgram == 3, allTokens.count >= 2 {
                    let key = (UInt64(UInt32(bitPattern: Int32(allTokens[allTokens.count - 2]))) << 32)
                        | UInt64(UInt32(bitPattern: Int32(allTokens[allTokens.count - 1])))
                    if let forbidden = trigramForbidden[key] {
                        for t in forbidden where t >= 0 && t < vocabSize {
                            ws.logitScratch[t] = -1e9
                        }
                    }
                } else if noRepeatNgram > 0 {
                    Self.applyNoRepeatNgram(&ws.logitScratch, history: allTokens, n: noRepeatNgram)
                }
                nextToken = Self.argmax(ws.logitScratch)
            }

            if currentToken >= 0 && currentToken < vocabSize && !ws.seenTokens[currentToken] {
                ws.seenTokens[currentToken] = true
                ws.seenTokenList.append(currentToken)
            }
            if noRepeatNgram == 3, allTokens.count >= 2 {
                let key = (UInt64(UInt32(bitPattern: Int32(allTokens[allTokens.count - 2]))) << 32)
                    | UInt64(UInt32(bitPattern: Int32(allTokens[allTokens.count - 1])))
                trigramForbidden[key, default: []].append(currentToken)
            }
            allTokens.append(currentToken)

            if nextToken == CohereAsrConfig.SpecialTokens.eosToken {
                sawEos = true
                break
            }
            outputTokens.append(nextToken)
            currentToken = nextToken
        }

        return DecodeOutput(tokens: outputTokens, hitCap: !sawEos)
    }

    private static func fillConstant(_ array: MLMultiArray, floatValue: Float, f16Bits: UInt16) {
        let count = array.count
        switch array.dataType {
        case .float32:
            var v = floatValue
            let ptr = array.dataPointer.bindMemory(to: Float.self, capacity: count)
            vDSP_vfill(&v, ptr, 1, vDSP_Length(count))
        case .float16:
            let ptr = array.dataPointer.bindMemory(to: UInt16.self, capacity: count)
            for i in 0..<count { ptr[i] = f16Bits }
        default:
            for i in 0..<count { array[i] = NSNumber(value: floatValue) }
        }
    }

    private static func fillCrossAttentionMask(_ mask: MLMultiArray, encoderSeqLen: Int, encoderValid: Int) {
        zeroFill(mask)
        let valid = max(0, min(encoderValid, encoderSeqLen))
        guard valid < encoderSeqLen else { return }
        let invalidValue: Float = -1.0e4
        switch mask.dataType {
        case .float32:
            var v = invalidValue
            let ptr = mask.dataPointer.bindMemory(to: Float.self, capacity: encoderSeqLen)
            vDSP_vfill(&v, ptr + valid, 1, vDSP_Length(encoderSeqLen - valid))
        case .float16:
            let ptr = mask.dataPointer.bindMemory(to: UInt16.self, capacity: encoderSeqLen)
            let bits = float16Bits(invalidValue)
            for i in valid..<encoderSeqLen { ptr[i] = bits }
        default:
            for i in valid..<encoderSeqLen {
                mask[[0, 0, 0, NSNumber(value: i)] as [NSNumber]] = NSNumber(value: invalidValue)
            }
        }
    }

    private static func copyLogitsFloat32(_ logits: MLMultiArray, into out: inout [Float]) {
        let count = logits.count
        if out.count != count { out = [Float](repeating: 0, count: count) }
        switch logits.dataType {
        case .float32:
            let src = logits.dataPointer.bindMemory(to: Float.self, capacity: count)
            out.withUnsafeMutableBufferPointer { buf in
                _ = memcpy(buf.baseAddress!, src, count * MemoryLayout<Float>.size)
            }
        case .float16:
            let src = logits.dataPointer.bindMemory(to: UInt16.self, capacity: count)
            out.withUnsafeMutableBufferPointer { buf in
                var srcBuf = vImage_Buffer(
                    data: UnsafeMutableRawPointer(mutating: src),
                    height: 1, width: vImagePixelCount(count),
                    rowBytes: count * MemoryLayout<UInt16>.size)
                var dstBuf = vImage_Buffer(
                    data: buf.baseAddress!, height: 1,
                    width: vImagePixelCount(count),
                    rowBytes: count * MemoryLayout<Float>.size)
                _ = vImageConvert_Planar16FtoPlanarF(&srcBuf, &dstBuf, 0)
            }
        default:
            for i in 0..<count { out[i] = logits[i].floatValue }
        }
    }

    // MARK: Helpers

    /// Build the self-attention additive mask for one decoding step.
    ///
    /// Dynamic path (RangeDim decoder): shape `[1, 1, 1, step+1]`, all zeros.
    /// The model's attended K/V slice is exactly `step+1` long.
    ///
    /// Static path (fixed-shape decoder): shape `[1, 1, 1, length]` where
    /// `length` is the decoder's cache length. The decoder attends over the
    /// full cache; positions `[0..=step]` get `0` (attend) and
    /// `[step+1..length-1]` get `-1e4` (masked — the cache slots aren't
    /// written yet).
    static func buildSelfAttentionMask(
        step: Int, length: Int, useStatic: Bool, dtype: MLMultiArrayDataType
    ) throws -> MLMultiArray {
        if !useStatic {
            let mask = try MLMultiArray(
                shape: [1, 1, 1, NSNumber(value: step + 1)], dataType: dtype)
            zeroFill(mask)
            return mask
        }

        let mask = try MLMultiArray(
            shape: [1, 1, 1, NSNumber(value: length)], dataType: dtype)
        zeroFill(mask)
        let firstBlocked = step + 1
        guard firstBlocked < length else { return mask }

        let invalidValue: Float = -1.0e4
        switch dtype {
        case .float32:
            let ptr = mask.dataPointer.bindMemory(to: Float.self, capacity: length)
            for i in firstBlocked..<length { ptr[i] = invalidValue }
        case .float16:
            let ptr = mask.dataPointer.bindMemory(to: UInt16.self, capacity: length)
            let bits = float16Bits(invalidValue)
            for i in firstBlocked..<length { ptr[i] = bits }
        default:
            for i in firstBlocked..<length {
                mask[[0, 0, 0, NSNumber(value: i)] as [NSNumber]] = NSNumber(value: invalidValue)
            }
        }
        return mask
    }

    static func buildCrossAttentionMask(
        encoderSeqLen: Int, encoderValid: Int, dtype: MLMultiArrayDataType
    ) throws -> MLMultiArray {
        let mask = try MLMultiArray(
            shape: [1, 1, 1, NSNumber(value: encoderSeqLen)], dataType: dtype)
        zeroFill(mask)
        let valid = max(0, min(encoderValid, encoderSeqLen))
        guard valid < encoderSeqLen else { return mask }

        // Fill invalid positions with -1e4 (additive mask).
        let invalidValue: Float = -1.0e4
        switch dtype {
        case .float32:
            let ptr = mask.dataPointer.bindMemory(to: Float.self, capacity: encoderSeqLen)
            for i in valid..<encoderSeqLen { ptr[i] = invalidValue }
        case .float16:
            let ptr = mask.dataPointer.bindMemory(to: UInt16.self, capacity: encoderSeqLen)
            let bits = float16Bits(invalidValue)
            for i in valid..<encoderSeqLen { ptr[i] = bits }
        default:
            for i in valid..<encoderSeqLen {
                mask[[0, 0, 0, NSNumber(value: i)] as [NSNumber]] = NSNumber(value: invalidValue)
            }
        }
        return mask
    }

    /// Convert a Float32 value to IEEE 754 binary16 bit pattern.
    private static func float16Bits(_ value: Float) -> UInt16 {
        var v = value
        var dst: UInt16 = 0
        withUnsafeMutablePointer(to: &v) { srcPtr in
            withUnsafeMutablePointer(to: &dst) { dstPtr in
                var srcBuf = vImage_Buffer(
                    data: UnsafeMutableRawPointer(srcPtr),
                    height: 1, width: 1, rowBytes: MemoryLayout<Float>.size)
                var dstBuf = vImage_Buffer(
                    data: UnsafeMutableRawPointer(dstPtr),
                    height: 1, width: 1, rowBytes: MemoryLayout<UInt16>.size)
                _ = vImageConvert_PlanarFtoPlanar16F(&srcBuf, &dstBuf, 0)
            }
        }
        return dst
    }

    static func copyLogitsFloat32(_ logits: MLMultiArray) -> [Float] {
        let count = logits.count
        var out = [Float](repeating: 0, count: count)
        switch logits.dataType {
        case .float32:
            let src = logits.dataPointer.bindMemory(to: Float.self, capacity: count)
            out.withUnsafeMutableBufferPointer { buf in
                _ = memcpy(buf.baseAddress, src, count * MemoryLayout<Float>.size)
            }
        case .float16:
            let src = logits.dataPointer.bindMemory(to: UInt16.self, capacity: count)
            out.withUnsafeMutableBufferPointer { buf in
                var srcBuf = vImage_Buffer(
                    data: UnsafeMutableRawPointer(mutating: src),
                    height: 1, width: vImagePixelCount(count),
                    rowBytes: count * MemoryLayout<UInt16>.size)
                var dstBuf = vImage_Buffer(
                    data: buf.baseAddress, height: 1,
                    width: vImagePixelCount(count),
                    rowBytes: count * MemoryLayout<Float>.size)
                _ = vImageConvert_Planar16FtoPlanarF(&srcBuf, &dstBuf, 0)
            }
        default:
            for i in 0..<count { out[i] = logits[i].floatValue }
        }
        return out
    }

    static func applyRepetitionPenalty(
        _ logits: inout [Float], history: [Int], penalty: Float
    ) {
        guard penalty != 1.0, !history.isEmpty else { return }
        var seen = Set<Int>()
        seen.reserveCapacity(history.count)
        for t in history where t >= 0 && t < logits.count { seen.insert(t) }
        for t in seen {
            let v = logits[t]
            logits[t] = (v >= 0) ? v / penalty : v * penalty
        }
    }

    static func applyNoRepeatNgram(_ logits: inout [Float], history: [Int], n: Int) {
        guard n > 0, history.count >= n - 1 else { return }
        if n == 1 {
            for t in history where t >= 0 && t < logits.count { logits[t] = -1e9 }
            return
        }
        let prefix = Array(history.suffix(n - 1))
        var forbidden = Set<Int>()
        let upper = history.count - (n - 1)
        if upper <= 0 { return }
        for i in 0..<upper {
            var match = true
            for j in 0..<(n - 1) where history[i + j] != prefix[j] {
                match = false
                break
            }
            if match {
                let idx = i + (n - 1)
                if idx < history.count { forbidden.insert(history[idx]) }
            }
        }
        for t in forbidden where t >= 0 && t < logits.count { logits[t] = -1e9 }
    }

    static func argmax(_ logits: [Float]) -> Int {
        var maxIdx: vDSP_Length = 0
        var maxVal: Float = 0
        logits.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            vDSP_maxvi(base, 1, &maxVal, &maxIdx, vDSP_Length(logits.count))
        }
        return Int(maxIdx)
    }

    static func zeroFill(_ array: MLMultiArray) {
        let count = array.count
        switch array.dataType {
        case .float32:
            let ptr = array.dataPointer.bindMemory(to: Float.self, capacity: count)
            memset(ptr, 0, count * MemoryLayout<Float>.size)
        case .float16:
            let ptr = array.dataPointer.bindMemory(to: UInt16.self, capacity: count)
            memset(ptr, 0, count * MemoryLayout<UInt16>.size)
        case .int32:
            let ptr = array.dataPointer.bindMemory(to: Int32.self, capacity: count)
            memset(ptr, 0, count * MemoryLayout<Int32>.size)
        default:
            for i in 0..<count {
                array[i] = NSNumber(value: 0)
            }
        }
    }

    // MARK: Detokenize with SentencePiece byte-fallback

    static func convertTokensToText(_ tokenIds: [Int], vocabulary: [Int: String]) -> String {
        guard !tokenIds.isEmpty else { return "" }
        var out = ""
        var byteBuf: [UInt8] = []

        @inline(__always) func flushBytes() {
            if !byteBuf.isEmpty {
                out.append(String(decoding: byteBuf, as: UTF8.self))
                byteBuf.removeAll(keepingCapacity: true)
            }
        }

        for tokenId in tokenIds {
            if tokenId <= 4 || tokenId == CohereAsrConfig.SpecialTokens.eosToken { continue }
            guard let piece = vocabulary[tokenId], !piece.isEmpty else { continue }
            if piece.hasPrefix("<|") { continue }
            if let b = parseByteFallback(piece) {
                byteBuf.append(b)
                continue
            }
            flushBytes()
            out.append(piece)
        }
        flushBytes()
        return out.replacingOccurrences(of: "\u{2581}", with: " ")
            .trimmingCharacters(in: .whitespaces)
    }

    static func parseByteFallback(_ piece: String) -> UInt8? {
        guard piece.count == 6, piece.hasPrefix("<0x"), piece.hasSuffix(">") else { return nil }
        let start = piece.index(piece.startIndex, offsetBy: 3)
        let end = piece.index(piece.endIndex, offsetBy: -1)
        return UInt8(piece[start..<end], radix: 16)
    }
}
