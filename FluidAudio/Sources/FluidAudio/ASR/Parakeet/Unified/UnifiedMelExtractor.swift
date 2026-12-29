@preconcurrency import CoreML
import Foundation

/// Native-Swift log-mel features for Parakeet Unified & Nemotron Unified,
/// backed by `FastMelSpectrogram` (Accelerate real FFT + `cblas_sgemm` + `vvlogf` + `vDSP` CMVN).
///
/// Writes directly into a reusable `[1, nMels, totalFrames]` Float32 `MLMultiArray` with zero
/// intermediate window copy, zero transpose, and zero per-window allocation.
final class UnifiedMelExtractor: @unchecked Sendable {
    private let fastMel: FastMelSpectrogram
    private let nMels: Int
    private let hopLength = 160

    /// Total samples in the (zero-padded) encoder window.
    let windowSamples: Int
    /// Fixed mel frame count the encoder expects for the window (center-padded:
    /// `windowSamples / hop + 1`). Matches the CoreML `mel_shape` last dim.
    let totalFrames: Int

    /// Reusable per-worker buffers for zero-allocation feature extraction.
    final class WorkerBuffers {
        let workspace: FastMelSpectrogram.Workspace
        let melArray: MLMultiArray
        let lengthArray: MLMultiArray
        let lengthPtr: UnsafeMutablePointer<Int32>

        init(fastMel: FastMelSpectrogram, nMels: Int, totalFrames: Int) throws {
            self.workspace = fastMel.makeWorkspace(maxFrames: totalFrames)
            self.melArray = try MLMultiArray(
                shape: [1, NSNumber(value: nMels), NSNumber(value: totalFrames)], dataType: .float32
            )
            self.lengthArray = try MLMultiArray(shape: [1], dataType: .int32)
            self.lengthPtr = lengthArray.dataPointer.bindMemory(to: Int32.self, capacity: 1)
        }
    }

    private var defaultBuffers: WorkerBuffers?

    init(windowSamples: Int, nMels: Int = 128) {
        self.windowSamples = windowSamples
        self.nMels = nMels
        self.totalFrames = windowSamples / hopLength + 1
        self.fastMel = FastMelSpectrogram(
            sampleRate: 16_000,
            nFFT: 512,
            winLength: 400,
            hopLength: 160,
            nMels: nMels,
            fMin: 0.0,
            fMax: 8_000.0,
            preemph: 0.97,
            logZeroGuard: powf(2, -24),
            cmvnEpsilon: 1.0e-5,
            paddingStyle: .constant,
            preemphEdge: .withTrailingZero,
            validFramesRule: .floorDiv
        )
    }

    func makeWorkerBuffers() throws -> WorkerBuffers {
        try WorkerBuffers(fastMel: fastMel, nMels: nMels, totalFrames: totalFrames)
    }

    /// Compute `(mel, melLength)` directly from an audio slice (no zero-padded window copy needed).
    func features(
        audioSlice: UnsafeBufferPointer<Float>,
        validCount: Int,
        endsAudio: Bool = false,
        buffers: WorkerBuffers? = nil
    ) throws -> (mel: MLMultiArray, length: MLMultiArray) {
        let buf: WorkerBuffers
        if let provided = buffers {
            buf = provided
        } else if let cached = defaultBuffers {
            buf = cached
        } else {
            buf = try makeWorkerBuffers()
            defaultBuffers = buf
        }

        let validFrames = fastMel.computeInto(
            audio: audioSlice,
            validCount: validCount,
            windowSamples: windowSamples,
            destination: buf.melArray,
            workspace: buf.workspace,
            validFrameCount: Self.validFrameCount(
                validCount: min(validCount, audioSlice.count), hopLength: hopLength,
                totalFrames: totalFrames, endsAudio: endsAudio)
        )
        buf.lengthPtr[0] = Int32(validFrames)
        return (buf.melArray, buf.lengthArray)
    }

    static func validFrameCount(validCount: Int, hopLength: Int, totalFrames: Int, endsAudio: Bool) -> Int {
        guard validCount > 0, totalFrames > 0 else { return 0 }
        guard endsAudio else { return min(validCount / hopLength, totalFrames) }
        // Three stride-2 stages need a masked step in the final receptive field to preserve the last token.
        let frames = min(validCount / hopLength + 1, totalFrames)
        let lastGroup = (frames - 1) % 8 + 1
        return frames - max(0, lastGroup - 6)
    }

    /// Backwards-compatible entry point taking a `[Float]` window.
    func features(window: [Float], validCount: Int) throws -> (mel: MLMultiArray, length: MLMultiArray) {
        try window.withUnsafeBufferPointer { ptr in
            try features(audioSlice: ptr, validCount: validCount)
        }
    }
}
