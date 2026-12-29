import Accelerate
@preconcurrency import CoreML
import Foundation

/// High-throughput Accelerate/vDSP/BLAS log-mel spectrogram extractor with per-feature CMVN.
///
/// Matches NeMo's `AudioToMelSpectrogramPreprocessor` (n_fft=512, win=400, hop=160,
/// 128 Slaney mels, preemph=0.97, natural-log + 2^-24 guard, per-feature CMVN ddof=1)
/// while writing directly into a fixed-shape `[1, nMels, fixedFrames]` Float32 `MLMultiArray`.
///
/// Key optimizations over per-frame scalar/complex-DFT extractors:
/// - Real-to-complex radix-2 `vDSP_fft_zrip` (2x fewer FFT ops than complex DFT)
/// - Computes only `activeFrames` (not trailing zero-padded frames)
/// - Single `cblas_sgemm` across all active frames directly into the `MLMultiArray` buffer
/// - Vectorized `vvlogf` and `vDSP` CMVN over contiguous mel rows (zero transpose)
public final class FastMelSpectrogram: @unchecked Sendable {

    public enum PaddingStyle: Sendable {
        /// Zero-pad by `nFFT / 2` on each side (Cohere, Parakeet Unified, Nemotron Unified).
        case constant
        /// Reflect-pad by `nFFT / 2` on each side (Parakeet TDT v3 CoreML Preprocessor).
        case reflect
    }

    public enum PreemphEdge: Sendable {
        /// Preemphasis over `audio[0..<validCount]` only (Cohere).
        case audioOnly
        /// Preemphasis over zero-padded window so index `validCount` gets `-preemph * audio[validCount - 1]` (NeMo).
        case withTrailingZero
    }

    public enum ValidFramesRule: Sendable {
        /// `min(validCount / hopLength, fixedFrames)` (Cohere, Parakeet Unified, Nemotron Unified).
        case floorDiv
        /// `min(validCount / hopLength + 1, fixedFrames)` (Parakeet TDT v3 Preprocessor).
        case floorDivPlusOne
    }

    public final class Workspace {
        var paddedAudio: [Float] = []
        var windowed: [Float]
        var realp: [Float]
        var imagp: [Float]
        var power: [Float] = []

        public init(nFFT: Int = 512, maxFrames: Int = 0, nBins: Int = 257) {
            self.windowed = [Float](repeating: 0, count: nFFT)
            self.realp = [Float](repeating: 0, count: nFFT / 2)
            self.imagp = [Float](repeating: 0, count: nFFT / 2)
            if maxFrames > 0 {
                self.power = [Float](repeating: 0, count: maxFrames * nBins)
            }
        }
    }

    public let sampleRate: Int
    public let nFFT: Int
    public let winLength: Int
    public let hopLength: Int
    public let nMels: Int
    public let nBins: Int
    public let preemph: Float
    public let logZeroGuard: Float
    public let cmvnEpsilon: Float
    public let paddingStyle: PaddingStyle
    public let preemphEdge: PreemphEdge
    public let validFramesRule: ValidFramesRule

    private let windowOffset: Int
    private let hannWindow: [Float]
    private let melFilterFlat: [Float]  // [nMels, nBins] row-major
    private let fftSetup: FFTSetup
    private let log2n: vDSP_Length

    public init(
        sampleRate: Int = 16_000,
        nFFT: Int = 512,
        winLength: Int = 400,
        hopLength: Int = 160,
        nMels: Int = 128,
        fMin: Float = 0.0,
        fMax: Float = 8_000.0,
        preemph: Float = 0.97,
        logZeroGuard: Float = 5.960_464_5e-08,  // 2^-24
        cmvnEpsilon: Float = 1.0e-5,
        paddingStyle: PaddingStyle = .constant,
        preemphEdge: PreemphEdge = .withTrailingZero,
        validFramesRule: ValidFramesRule = .floorDiv
    ) {
        self.sampleRate = sampleRate
        self.nFFT = nFFT
        self.winLength = winLength
        self.hopLength = hopLength
        self.nMels = nMels
        self.nBins = nFFT / 2 + 1
        self.preemph = preemph
        self.logZeroGuard = logZeroGuard
        self.cmvnEpsilon = cmvnEpsilon
        self.paddingStyle = paddingStyle
        self.preemphEdge = preemphEdge
        self.validFramesRule = validFramesRule
        self.windowOffset = (nFFT - winLength) / 2

        // Symmetric Hann window (periodic=false).
        var hann = [Float](repeating: 0, count: winLength)
        if winLength > 1 {
            let denom = Float(winLength - 1)
            for i in 0..<winLength {
                hann[i] = 0.5 * (1.0 - cos(2.0 * .pi * Float(i) / denom))
            }
        }
        self.hannWindow = hann

        self.melFilterFlat = Self.createSlaneyFilterbankFlat(
            sampleRate: sampleRate, nFFT: nFFT, nMels: nMels, fMin: fMin, fMax: fMax
        )

        let log2n = vDSP_Length(Int(log2(Double(nFFT))))
        self.log2n = log2n
        guard let setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else {
            fatalError("vDSP_create_fftsetup failed for nFFT=\(nFFT)")
        }
        self.fftSetup = setup
    }

    deinit {
        vDSP_destroy_fftsetup(fftSetup)
    }

    public func makeWorkspace(maxFrames: Int = 0) -> Workspace {
        Workspace(nFFT: nFFT, maxFrames: maxFrames, nBins: nBins)
    }

    /// Compute normalized log-mel features directly into `destination` (`[1, nMels, fixedFrames]`, Float32).
    ///
    /// - Parameters:
    ///   - audio: Raw 16 kHz mono samples (only `audio[0..<validCount]` are read).
    ///   - validCount: Number of valid audio samples at the front of `audio`.
    ///   - windowSamples: Total padded sample window length (e.g. `240_000` for 15s, `99_840` for streaming).
    ///   - destination: Pre-allocated Float32 `MLMultiArray` of shape `[1, nMels, fixedFrames]`.
    ///   - workspace: Optional reusable scratch buffers (thread-local to caller).
    /// - Returns: Valid mel frame count (`mel_length`) written to `destination`.
    @discardableResult
    public func computeInto(
        audio: UnsafeBufferPointer<Float>,
        validCount: Int,
        windowSamples: Int,
        destination: MLMultiArray,
        workspace: Workspace? = nil,
        validFrameCount: Int? = nil
    ) -> Int {
        let fixedFrames = destination.shape[2].intValue
        let melRowStride = destination.strides[1].intValue
        let melBase = destination.dataPointer.bindMemory(to: Float.self, capacity: nMels * melRowStride)

        let clampedValid = max(0, min(validCount, min(audio.count, windowSamples)))
        let rawValidFrames: Int
        switch validFramesRule {
        case .floorDiv:
            rawValidFrames = clampedValid / hopLength
        case .floorDivPlusOne:
            rawValidFrames = clampedValid / hopLength + 1
        }
        let activeFrames = min(max(0, validFrameCount ?? rawValidFrames), clampedValid / hopLength + 1, fixedFrames)

        guard activeFrames > 0, clampedValid > 0, let audioBase = audio.baseAddress else {
            for m in 0..<nMels {
                memset(melBase + m * melRowStride, 0, fixedFrames * MemoryLayout<Float>.stride)
            }
            return 0
        }

        let ws = workspace ?? Workspace(nFFT: nFFT, maxFrames: activeFrames, nBins: nBins)
        let padSize = nFFT / 2
        // Frame `activeFrames - 1` accesses up to `(activeFrames - 1) * hopLength + windowOffset + winLength`
        // in `paddedAudio`. Ensure `paddedAudio` covers both the window and reflect-padding source.
        let requiredSamplesForFrames = max(
            clampedValid + (preemphEdge == .withTrailingZero ? 1 : 0),
            (activeFrames - 1) * hopLength + windowOffset + winLength - padSize
        )
        let effectiveAudioLen = min(windowSamples, max(clampedValid, requiredSamplesForFrames))
        let paddedLen = effectiveAudioLen + 2 * padSize

        if ws.paddedAudio.count < paddedLen {
            ws.paddedAudio = [Float](repeating: 0, count: paddedLen)
        }
        let powerCount = activeFrames * nBins
        if ws.power.count < powerCount {
            ws.power = [Float](repeating: 0, count: powerCount)
        }

        // 1. Preemphasis + center padding into ws.paddedAudio.
        ws.paddedAudio.withUnsafeMutableBufferPointer { padBuf in
            let padBase = padBuf.baseAddress!
            // Zero left pad and tail beyond clampedValid.
            memset(padBase, 0, padSize * MemoryLayout<Float>.stride)
            let tailStart = padSize + clampedValid
            if tailStart < paddedLen {
                memset(padBase + tailStart, 0, (paddedLen - tailStart) * MemoryLayout<Float>.stride)
            }

            if preemph == 0 {
                memcpy(padBase + padSize, audioBase, clampedValid * MemoryLayout<Float>.stride)
            } else {
                padBase[padSize] = audioBase[0]
                if clampedValid > 1 {
                    var negPreemph = -preemph
                    vDSP_vsma(
                        audioBase, 1,
                        &negPreemph,
                        audioBase + 1, 1,
                        padBase + padSize + 1, 1,
                        vDSP_Length(clampedValid - 1)
                    )
                }
                if preemphEdge == .withTrailingZero, clampedValid < effectiveAudioLen {
                    padBase[padSize + clampedValid] = -preemph * audioBase[clampedValid - 1]
                }
            }

            if paddingStyle == .reflect {
                // Reflect left boundary: padBase[padSize - k] = padBase[padSize + k]
                let leftRef = min(padSize, effectiveAudioLen - 1)
                if leftRef > 0 {
                    for k in 1...leftRef {
                        padBase[padSize - k] = padBase[padSize + k]
                    }
                }
                // Reflect right boundary only if the full window is occupied (else tail is zeros).
                if effectiveAudioLen == windowSamples, clampedValid == windowSamples {
                    let rightRef = min(padSize, effectiveAudioLen - 1)
                    let lastIdx = padSize + effectiveAudioLen - 1
                    if rightRef > 0 {
                        for k in 1...rightRef {
                            padBase[lastIdx + k] = padBase[lastIdx - k]
                        }
                    }
                }
            }

            // 2. STFT power spectrum [activeFrames, nBins] via real-to-complex vDSP_fft_zrip.
            let halfN = nFFT / 2
            let winLenV = vDSP_Length(winLength)
            let halfNV = vDSP_Length(halfN)
            let interiorV = vDSP_Length(halfN - 1)
            var quarter: Float = 0.25

            hannWindow.withUnsafeBufferPointer { hannBuf in
                let hannBase = hannBuf.baseAddress!
                ws.windowed.withUnsafeMutableBufferPointer { winBuf in
                    let winBase = winBuf.baseAddress!
                    // Keep symmetric zero padding around winLength clean.
                    if windowOffset > 0 {
                        memset(winBase, 0, windowOffset * MemoryLayout<Float>.stride)
                        let rightZeroStart = windowOffset + winLength
                        if rightZeroStart < nFFT {
                            memset(winBase + rightZeroStart, 0, (nFFT - rightZeroStart) * MemoryLayout<Float>.stride)
                        }
                    }
                    ws.realp.withUnsafeMutableBufferPointer { rBuf in
                        ws.imagp.withUnsafeMutableBufferPointer { iBuf in
                            ws.power.withUnsafeMutableBufferPointer { powBuf in
                                let rBase = rBuf.baseAddress!
                                let iBase = iBuf.baseAddress!
                                let powBase = powBuf.baseAddress!
                                var split = DSPSplitComplex(realp: rBase, imagp: iBase)
                                var interiorSplit = DSPSplitComplex(realp: rBase + 1, imagp: iBase + 1)

                                winBase.withMemoryRebound(to: DSPComplex.self, capacity: halfN) { cWin in
                                    for frame in 0..<activeFrames {
                                        let srcStart = frame * hopLength + windowOffset
                                        vDSP_vmul(
                                            padBase + srcStart, 1,
                                            hannBase, 1,
                                            winBase + windowOffset, 1,
                                            winLenV
                                        )
                                        vDSP_ctoz(cWin, 2, &split, 1, halfNV)
                                        vDSP_fft_zrip(fftSetup, &split, 1, log2n, FFTDirection(kFFTDirection_Forward))

                                        let powRow = powBase + frame * nBins
                                        let dc = rBase[0]
                                        let ny = iBase[0]
                                        powRow[0] = 0.25 * dc * dc
                                        powRow[halfN] = 0.25 * ny * ny
                                        vDSP_zvmags(&interiorSplit, 1, powRow + 1, 1, interiorV)
                                        vDSP_vsmul(powRow + 1, 1, &quarter, powRow + 1, 1, interiorV)
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }

        // 3. Mel filterbank: mel[nMels, activeFrames] = filter[nMels, nBins] * power^T[nBins, activeFrames]
        // Written directly into destination [1, nMels, fixedFrames] with ldc = melRowStride.
        melFilterFlat.withUnsafeBufferPointer { filterBuf in
            ws.power.withUnsafeBufferPointer { powBuf in
                cblas_sgemm(
                    CblasRowMajor,
                    CblasNoTrans,
                    CblasTrans,
                    Int32(nMels),
                    Int32(activeFrames),
                    Int32(nBins),
                    1.0,
                    filterBuf.baseAddress!,
                    Int32(nBins),
                    powBuf.baseAddress!,
                    Int32(nBins),
                    0.0,
                    melBase,
                    Int32(melRowStride)
                )
            }
        }

        // 4. Vectorized natural log + per-feature CMVN (ddof=1) + zero trailing pad frames.
        var logGuard = logZeroGuard
        var count32 = Int32(activeFrames)
        let activeLenV = vDSP_Length(activeFrames)
        let invDOF: Float = activeFrames > 1 ? 1.0 / Float(activeFrames - 1) : 0.0
        let trailingBytes = (fixedFrames - activeFrames) * MemoryLayout<Float>.stride

        for m in 0..<nMels {
            let row = melBase + m * melRowStride
            vDSP_vsadd(row, 1, &logGuard, row, 1, activeLenV)
            vvlogf(row, row, &count32)

            if activeFrames > 1 {
                var mean: Float = 0
                vDSP_meanv(row, 1, &mean, activeLenV)
                var negMean = -mean
                vDSP_vsadd(row, 1, &negMean, row, 1, activeLenV)
                var ssq: Float = 0
                vDSP_svesq(row, 1, &ssq, activeLenV)
                var std = sqrt(ssq * invDOF)
                if !std.isFinite { std = 0 }
                var invDenom = 1.0 / (std + cmvnEpsilon)
                vDSP_vsmul(row, 1, &invDenom, row, 1, activeLenV)
            }

            if trailingBytes > 0 {
                memset(row + activeFrames, 0, trailingBytes)
            }
        }

        return activeFrames
    }

    // MARK: - Slaney Mel Filterbank

    private static func createSlaneyFilterbankFlat(
        sampleRate: Int, nFFT: Int, nMels: Int, fMin: Float, fMax: Float
    ) -> [Float] {
        let nBins = nFFT / 2 + 1
        var fftFreqs = [Float](repeating: 0, count: nBins)
        for k in 0..<nBins {
            fftFreqs[k] = Float(sampleRate) * Float(k) / Float(nFFT)
        }

        let melMin = hzToMelSlaney(fMin)
        let melMax = hzToMelSlaney(fMax)
        let step = (melMax - melMin) / Float(nMels + 1)
        var hzPoints = [Float](repeating: 0, count: nMels + 2)
        for i in 0..<(nMels + 2) {
            hzPoints[i] = melToHzSlaney(melMin + Float(i) * step)
        }

        var flat = [Float](repeating: 0, count: nMels * nBins)
        for m in 0..<nMels {
            let lower = hzPoints[m]
            let center = hzPoints[m + 1]
            let upper = hzPoints[m + 2]
            let leftDen = max(center - lower, 1e-10)
            let rightDen = max(upper - center, 1e-10)
            let enorm: Float = 2.0 / max(upper - lower, 1e-10)
            let rowBase = m * nBins
            for k in 0..<nBins {
                let f = fftFreqs[k]
                if f < lower || f > upper { continue }
                let tri = (f <= center) ? (f - lower) / leftDen : (upper - f) / rightDen
                flat[rowBase + k] = tri * enorm
            }
        }
        return flat
    }

    private static let slaneyMinLogHz: Float = 1000.0
    private static let slaneyMinLogMel: Float = 15.0
    private static let slaneyLogStep: Float = log(Float(6.4)) / 27.0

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
