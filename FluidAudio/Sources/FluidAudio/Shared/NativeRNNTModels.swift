import Accelerate
@preconcurrency import CoreML
import Foundation

// MARK: - CoreML MIL Blobfile Loader

/// Parses `model.mil` const blob references and loads FP16/FP32 tensors directly from
/// `weights/weight.bin` into contiguous Float32 arrays.
enum MILWeightLoader {
    struct BlobRef {
        let name: String
        let dtype: String
        let shape: [Int]
        let offset: UInt64
    }

    struct MILProgram {
        let text: String
        let blobs: [String: BlobRef]
        let weightData: Data
    }

    private static let blobMagic: UInt32 = 0xDEAD_BEEF
    private static let dtypeFloat16: UInt32 = 1
    private static let dtypeFloat32: UInt32 = 2

    static func open(modelDirectory: URL) -> MILProgram? {
        let milURL = modelDirectory.appendingPathComponent("model.mil")
        let weightURL = modelDirectory.appendingPathComponent("weights/weight.bin")
        guard let milText = try? String(contentsOf: milURL, encoding: .utf8),
            let weightData = try? Data(contentsOf: weightURL, options: .mappedIfSafe)
        else { return nil }

        // Match: tensor<fp16, [640, 1024]> var_name = const()[... BLOBFILE(... offset = tensor<uint64, []>(64)))];
        let pattern =
            #"tensor<(\w+),\s*\[([\d,\s]+)\]>\s+(\w+)\s*=\s*const\(\)\[[^\n]*?offset\s*=\s*tensor<uint64,\s*\[\]>\((\d+)\)"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let nsText = milText as NSString
        let matches = regex.matches(in: milText, range: NSRange(location: 0, length: nsText.length))

        var blobs: [String: BlobRef] = [:]
        blobs.reserveCapacity(matches.count)
        for m in matches where m.numberOfRanges == 5 {
            let dtype = nsText.substring(with: m.range(at: 1))
            let shapeStr = nsText.substring(with: m.range(at: 2))
            let name = nsText.substring(with: m.range(at: 3))
            let offsetStr = nsText.substring(with: m.range(at: 4))
            let shape = shapeStr.split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
            guard let offset = UInt64(offsetStr), !shape.isEmpty else { continue }
            blobs[name] = BlobRef(name: name, dtype: dtype, shape: shape, offset: offset)
        }
        return MILProgram(text: milText, blobs: blobs, weightData: weightData)
    }

    static func loadFloat32(_ ref: BlobRef, from weightData: Data) -> [Float]? {
        let count = ref.shape.reduce(1, *)
        guard count > 0 else { return nil }
        let headerOffset = Int(ref.offset)
        guard headerOffset >= 0, headerOffset + 64 <= weightData.count else { return nil }

        return weightData.withUnsafeBytes { rawBuf -> [Float]? in
            guard let base = rawBuf.baseAddress else { return nil }
            let hdr = base.advanced(by: headerOffset)
            let magic = hdr.loadUnaligned(fromByteOffset: 0, as: UInt32.self)
            guard magic == blobMagic else { return nil }
            let fileDtype = hdr.loadUnaligned(fromByteOffset: 4, as: UInt32.self)
            let sizeInBytes = Int(hdr.loadUnaligned(fromByteOffset: 8, as: UInt64.self))
            let dataOffset = Int(hdr.loadUnaligned(fromByteOffset: 16, as: UInt64.self))
            guard dataOffset >= 0, dataOffset + sizeInBytes <= weightData.count else { return nil }

            let dataPtr = base.advanced(by: dataOffset)
            var out = [Float](repeating: 0, count: count)

            if fileDtype == dtypeFloat16 && sizeInBytes == count * 2 {
                out.withUnsafeMutableBufferPointer { dstBuf in
                    var src = vImage_Buffer(
                        data: UnsafeMutableRawPointer(mutating: dataPtr),
                        height: 1,
                        width: vImagePixelCount(count),
                        rowBytes: count * 2
                    )
                    var dst = vImage_Buffer(
                        data: dstBuf.baseAddress!,
                        height: 1,
                        width: vImagePixelCount(count),
                        rowBytes: count * 4
                    )
                    _ = vImageConvert_Planar16FtoPlanarF(&src, &dst, 0)
                }
                return out
            } else if fileDtype == dtypeFloat32 && sizeInBytes == count * 4 {
                out.withUnsafeMutableBufferPointer { dstBuf in
                    memcpy(dstBuf.baseAddress!, dataPtr, count * 4)
                }
                return out
            }
            return nil
        }
    }

    static func extractArg(_ argName: String, in callBody: String) -> String? {
        let pattern = "\\b\(argName)\\s*=\\s*(\\w+)"
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let ns = callBody as NSString
        guard let m = regex.firstMatch(in: callBody, range: NSRange(location: 0, length: ns.length)),
            m.numberOfRanges == 2
        else { return nil }
        return ns.substring(with: m.range(at: 1))
    }
}

// MARK: - Native Parakeet/Unified LSTM Prediction Network

/// Pure Accelerate/BLAS implementation of the Parakeet / Unified RNNT/TDT prediction network
/// (Embedding lookup + 1- or 2-layer forward LSTM).
///
/// Loads weights directly from `Decoder.mlmodelc/weights/weight.bin` (skipping `MLModel.load`)
/// and executes each step via fused `[W_ih | W_hh]` BLAS `cblas_sgemv` + `vForce` activations.
public final class NativeParakeetDecoder: @unchecked Sendable {
    public struct LSTMLayer: Sendable {
        /// Horizontally concatenated `[W_ih | W_hh]` of shape `[4 * hidden, inputDim + hidden]` row-major.
        let fusedWeight: [Float]
        /// Bias `[4 * hidden]` in CoreML MIL gate order `[i, o, f, z]`.
        let bias: [Float]
        let inputDim: Int
        let hiddenDim: Int
    }

    public let vocabCount: Int
    public let hiddenDim: Int
    public let numLayers: Int
    /// Row-major `[vocabCount, hiddenDim]`.
    private let embedding: [Float]
    private let layers: [LSTMLayer]

    public struct State: Sendable {
        /// Concatenated across layers: `[numLayers * hiddenDim]`.
        public var h: [Float]
        /// Concatenated across layers: `[numLayers * hiddenDim]`.
        public var c: [Float]
        public let numLayers: Int
        public let hiddenDim: Int

        public init(numLayers: Int, hiddenDim: Int) {
            self.numLayers = numLayers
            self.hiddenDim = hiddenDim
            self.h = [Float](repeating: 0, count: numLayers * hiddenDim)
            self.c = [Float](repeating: 0, count: numLayers * hiddenDim)
        }

        public mutating func reset() {
            h.withUnsafeMutableBufferPointer { memset($0.baseAddress!, 0, $0.count * MemoryLayout<Float>.stride) }
            c.withUnsafeMutableBufferPointer { memset($0.baseAddress!, 0, $0.count * MemoryLayout<Float>.stride) }
        }
    }

    public final class Scratch {
        var xh: [Float]
        var gates: [Float]
        var tmp: [Float]
        var output: [Float]

        public init(hiddenDim: Int) {
            self.xh = [Float](repeating: 0, count: 2 * hiddenDim)
            self.gates = [Float](repeating: 0, count: 4 * hiddenDim)
            self.tmp = [Float](repeating: 0, count: hiddenDim)
            self.output = [Float](repeating: 0, count: hiddenDim)
        }
    }

    public init?(modelDirectory: URL) {
        guard let prog = MILWeightLoader.open(modelDirectory: modelDirectory) else { return nil }

        // 1. Locate embedding table from gather(..., x = <embedVar>).
        guard let gatherRegex = try? NSRegularExpression(pattern: #"=\s*gather\(([^)]+)\)"#) else { return nil }
        let nsText = prog.text as NSString
        guard let gatherMatch = gatherRegex.firstMatch(in: prog.text, range: NSRange(location: 0, length: nsText.length)),
            let embedName = MILWeightLoader.extractArg("x", in: nsText.substring(with: gatherMatch.range(at: 1))),
            let embedBlob = prog.blobs[embedName],
            embedBlob.shape.count == 2,
            let embedWeights = MILWeightLoader.loadFloat32(embedBlob, from: prog.weightData)
        else { return nil }

        let vocabCount = embedBlob.shape[0]
        let hiddenDim = embedBlob.shape[1]

        // 2. Locate all forward lstm(...) ops in execution order.
        guard let lstmRegex = try? NSRegularExpression(pattern: #"=\s*lstm\(([^)]+)\)"#) else { return nil }
        let lstmMatches = lstmRegex.matches(in: prog.text, range: NSRange(location: 0, length: nsText.length))
        guard !lstmMatches.isEmpty else { return nil }

        var parsedLayers: [LSTMLayer] = []
        parsedLayers.reserveCapacity(lstmMatches.count)
        for m in lstmMatches {
            let body = nsText.substring(with: m.range(at: 1))
            guard let wihName = MILWeightLoader.extractArg("weight_ih", in: body),
                let whhName = MILWeightLoader.extractArg("weight_hh", in: body),
                let biasName = MILWeightLoader.extractArg("bias", in: body),
                let wihBlob = prog.blobs[wihName],
                let whhBlob = prog.blobs[whhName],
                let biasBlob = prog.blobs[biasName],
                wihBlob.shape.count == 2,
                whhBlob.shape.count == 2,
                biasBlob.shape.count == 1,
                wihBlob.shape[0] == 4 * hiddenDim,
                whhBlob.shape[0] == 4 * hiddenDim,
                whhBlob.shape[1] == hiddenDim,
                biasBlob.shape[0] == 4 * hiddenDim,
                let wih = MILWeightLoader.loadFloat32(wihBlob, from: prog.weightData),
                let whh = MILWeightLoader.loadFloat32(whhBlob, from: prog.weightData),
                let bias = MILWeightLoader.loadFloat32(biasBlob, from: prog.weightData)
            else { return nil }

            let inputDim = wihBlob.shape[1]
            let rows = 4 * hiddenDim
            let fusedCols = inputDim + hiddenDim
            var fused = [Float](repeating: 0, count: rows * fusedCols)
            wih.withUnsafeBufferPointer { ihBuf in
                whh.withUnsafeBufferPointer { hhBuf in
                    fused.withUnsafeMutableBufferPointer { dstBuf in
                        let ihBase = ihBuf.baseAddress!
                        let hhBase = hhBuf.baseAddress!
                        let dstBase = dstBuf.baseAddress!
                        for r in 0..<rows {
                            let dstRow = dstBase + r * fusedCols
                            memcpy(dstRow, ihBase + r * inputDim, inputDim * MemoryLayout<Float>.stride)
                            memcpy(dstRow + inputDim, hhBase + r * hiddenDim, hiddenDim * MemoryLayout<Float>.stride)
                        }
                    }
                }
            }
            parsedLayers.append(LSTMLayer(fusedWeight: fused, bias: bias, inputDim: inputDim, hiddenDim: hiddenDim))
        }

        self.vocabCount = vocabCount
        self.hiddenDim = hiddenDim
        self.numLayers = parsedLayers.count
        self.embedding = embedWeights
        self.layers = parsedLayers
    }

    public func makeState() -> State {
        State(numLayers: numLayers, hiddenDim: hiddenDim)
    }

    public func makeScratch() -> Scratch {
        Scratch(hiddenDim: hiddenDim)
    }

    /// Run one prediction-network step on `token`, mutating `state` in place and writing
    /// the `[hiddenDim]` decoder output into `scratch.output`.
    public func step(token: Int, state: inout State, scratch: Scratch) {
        let H = hiddenDim
        let idx = token >= 0 ? token : (token + vocabCount)
        let clampedIdx = max(0, min(idx, vocabCount - 1))

        // 1. Embedding lookup -> scratch.output (used as layer 0 input x).
        embedding.withUnsafeBufferPointer { embBuf in
            scratch.output.withUnsafeMutableBufferPointer { outBuf in
                memcpy(outBuf.baseAddress!, embBuf.baseAddress! + clampedIdx * H, H * MemoryLayout<Float>.stride)
            }
        }

        let rows32 = Int32(4 * H)
        let threeH32 = Int32(3 * H)
        let h32 = Int32(H)
        let hLen = vDSP_Length(H)
        let threeHLen = vDSP_Length(3 * H)
        var one: Float = 1.0
        var negOne: Float = -1.0

        // 2. Forward LSTM layers (CoreML MIL gate order: [i, f, o, z]).
        for l in 0..<numLayers {
            let layer = layers[l]
            let cols = layer.inputDim + H
            let layerOffset = l * H

            // Pack [x; h_prev] into scratch.xh and initialize gates with bias.
            scratch.output.withUnsafeBufferPointer { xBuf in
                state.h.withUnsafeMutableBufferPointer { hBuf in
                    state.c.withUnsafeMutableBufferPointer { cBuf in
                        scratch.xh.withUnsafeMutableBufferPointer { xhBuf in
                            scratch.gates.withUnsafeMutableBufferPointer { gBuf in
                                scratch.tmp.withUnsafeMutableBufferPointer { tmpBuf in
                                    let xBase = xBuf.baseAddress!
                                    let hLayer = hBuf.baseAddress! + layerOffset
                                    let cLayer = cBuf.baseAddress! + layerOffset
                                    let xhBase = xhBuf.baseAddress!
                                    let gBase = gBuf.baseAddress!
                                    let tmpBase = tmpBuf.baseAddress!

                                    memcpy(xhBase, xBase, layer.inputDim * MemoryLayout<Float>.stride)
                                    memcpy(xhBase + layer.inputDim, hLayer, H * MemoryLayout<Float>.stride)

                                    layer.bias.withUnsafeBufferPointer { bBuf in
                                        memcpy(gBase, bBuf.baseAddress!, 4 * H * MemoryLayout<Float>.stride)
                                    }

                                    // gates = fusedWeight * [x; h_prev] + bias
                                    layer.fusedWeight.withUnsafeBufferPointer { wBuf in
                                        cblas_sgemv(
                                            CblasRowMajor,
                                            CblasNoTrans,
                                            rows32,
                                            Int32(cols),
                                            1.0,
                                            wBuf.baseAddress!,
                                            Int32(cols),
                                            xhBase,
                                            1,
                                            1.0,
                                            gBase,
                                            1
                                        )
                                    }

                                    // Sigmoid for i, f, o (first 3*H entries): 1 / (1 + exp(-x))
                                    vDSP_vsmul(gBase, 1, &negOne, gBase, 1, threeHLen)
                                    var count3 = threeH32
                                    vvexpf(gBase, gBase, &count3)
                                    vDSP_vsadd(gBase, 1, &one, gBase, 1, threeHLen)
                                    vDSP_svdiv(&one, gBase, 1, gBase, 1, threeHLen)

                                    // Tanh for z (last H entries)
                                    let iPtr = gBase
                                    let fPtr = gBase + H
                                    let oPtr = gBase + 2 * H
                                    let zPtr = gBase + 3 * H
                                    var countH = h32
                                    vvtanhf(zPtr, zPtr, &countH)

                                    // c_new = f * c_prev + i * z
                                    vDSP_vmul(fPtr, 1, cLayer, 1, cLayer, 1, hLen)
                                    vDSP_vma(iPtr, 1, zPtr, 1, cLayer, 1, cLayer, 1, hLen)

                                    // h_new = o * tanh(c_new)
                                    vvtanhf(tmpBase, cLayer, &countH)
                                    vDSP_vmul(oPtr, 1, tmpBase, 1, hLayer, 1, hLen)
                                }
                            }
                        }
                    }
                }
            }

            // Output of layer l becomes input to layer l+1 (and final decoder output).
            state.h.withUnsafeBufferPointer { hBuf in
                scratch.output.withUnsafeMutableBufferPointer { outBuf in
                    memcpy(outBuf.baseAddress!, hBuf.baseAddress! + layerOffset, H * MemoryLayout<Float>.stride)
                }
            }
        }
    }
}

// MARK: - Native Parakeet/Unified Joint Network

/// Pure Accelerate/BLAS implementation of Parakeet / Unified JointDecision networks
/// (`enc_linear + pred_linear -> ReLU -> out_linear -> argmax`).
///
/// Key optimizations:
/// - Batch-projects all encoder frames at once via one `cblas_sgemm` (`A^T @ W_enc^T`) with zero transpose copy
/// - Fuses `b_enc + b_pred` into `bCombined` once at load time
/// - Projects decoder output only once per emitted non-blank token
/// - Supports speculative multi-frame batching (`cblas_sgemm` across `B` frames at once) so `W_out` is read once per batch
/// - Skips softmax & top-K on blank frames (and skips top-K whenever language filtering is inactive)
public final class NativeParakeetJoint: @unchecked Sendable {
    public let encDim: Int
    public let predDim: Int
    public let jointDim: Int
    public let outDim: Int
    public let vocabSize: Int
    public let numDurations: Int

    /// `[jointDim, encDim]` row-major.
    private let wEnc: [Float]
    /// `[jointDim, predDim]` row-major.
    private let wPred: [Float]
    /// `bEnc + bPred`, `[jointDim]`.
    private let bCombined: [Float]
    /// `[outDim, jointDim]` row-major.
    private let wOut: [Float]
    /// `[outDim]`.
    private let bOut: [Float]

    public final class Workspace {
        /// Projected encoder frames `[maxFrames, jointDim]`.
        var encProj: [Float] = []
        /// Current decoder projection `[jointDim]`.
        var decProj: [Float]
        /// Speculative batch hidden activations `[batchSize, jointDim]`.
        var batchHidden: [Float]
        /// Speculative batch logits `[batchSize, outDim]`.
        var batchLogits: [Float]
        /// Scratch for softmax probability computation `[vocabSize]`.
        var expBuf: [Float]
        let batchSize: Int

        public init(jointDim: Int, outDim: Int, vocabSize: Int, batchSize: Int = 8) {
            self.batchSize = batchSize
            self.decProj = [Float](repeating: 0, count: jointDim)
            self.batchHidden = [Float](repeating: 0, count: batchSize * jointDim)
            self.batchLogits = [Float](repeating: 0, count: batchSize * outDim)
            self.expBuf = [Float](repeating: 0, count: vocabSize)
        }
    }

    public init?(modelDirectory: URL, numDurations: Int) {
        guard let prog = MILWeightLoader.open(modelDirectory: modelDirectory) else { return nil }
        guard let linearRegex = try? NSRegularExpression(pattern: #"=\s*linear\(([^)]+)\)"#) else { return nil }
        let nsText = prog.text as NSString
        let matches = linearRegex.matches(in: prog.text, range: NSRange(location: 0, length: nsText.length))
        guard matches.count == 3 else { return nil }

        func loadLinear(_ match: NSTextCheckingResult) -> (w: [Float], b: [Float], shape: [Int])? {
            let body = nsText.substring(with: match.range(at: 1))
            guard let wName = MILWeightLoader.extractArg("weight", in: body),
                let bName = MILWeightLoader.extractArg("bias", in: body),
                let wBlob = prog.blobs[wName],
                let bBlob = prog.blobs[bName],
                wBlob.shape.count == 2,
                bBlob.shape.count == 1,
                wBlob.shape[0] == bBlob.shape[0],
                let w = MILWeightLoader.loadFloat32(wBlob, from: prog.weightData),
                let b = MILWeightLoader.loadFloat32(bBlob, from: prog.weightData)
            else { return nil }
            return (w, b, wBlob.shape)
        }

        guard let encLin = loadLinear(matches[0]),
            let predLin = loadLinear(matches[1]),
            let outLin = loadLinear(matches[2])
        else { return nil }

        let jointDim = encLin.shape[0]
        let encDim = encLin.shape[1]
        let predDim = predLin.shape[1]
        let outDim = outLin.shape[0]
        guard predLin.shape[0] == jointDim,
            outLin.shape[1] == jointDim,
            outDim > numDurations
        else { return nil }

        var bCombined = [Float](repeating: 0, count: jointDim)
        for i in 0..<jointDim {
            bCombined[i] = encLin.b[i] + predLin.b[i]
        }

        self.encDim = encDim
        self.predDim = predDim
        self.jointDim = jointDim
        self.outDim = outDim
        self.numDurations = numDurations
        self.vocabSize = outDim - numDurations
        self.wEnc = encLin.w
        self.wPred = predLin.w
        self.bCombined = bCombined
        self.wOut = outLin.w
        self.bOut = outLin.b
    }

    public func makeWorkspace(batchSize: Int = 8) -> Workspace {
        Workspace(jointDim: jointDim, outDim: outDim, vocabSize: vocabSize, batchSize: batchSize)
    }

    /// Project `encoded` frames `frameRange` into `workspace.encProj` (`[frameRange.count, jointDim]`).
    ///
    /// Supports both `[1, encDim, T]` (channel-first, standard Parakeet/Unified encoder output)
    /// and `[1, T, encDim]` layouts.
    public func projectEncoder(
        encoded: MLMultiArray,
        frameRange: Range<Int>,
        workspace: Workspace
    ) -> Bool {
        let frameCount = frameRange.count
        guard frameCount > 0, encoded.dataType == .float32, encoded.shape.count == 3 else { return false }
        let d1 = encoded.shape[1].intValue
        let d2 = encoded.shape[2].intValue
        let s1 = encoded.strides[1].intValue
        let s2 = encoded.strides[2].intValue
        let needed = frameCount * jointDim
        if workspace.encProj.count < needed {
            workspace.encProj = [Float](repeating: 0, count: needed)
        }

        let encBase = encoded.dataPointer.bindMemory(to: Float.self, capacity: encoded.count)

        if d1 == encDim && s2 == 1 {
            // [1, encDim, T] with contiguous time axis:
            // encProj[frameCount, jointDim] = A^T[frameCount, encDim] @ W_enc^T[encDim, jointDim]
            wEnc.withUnsafeBufferPointer { wBuf in
                workspace.encProj.withUnsafeMutableBufferPointer { dstBuf in
                    cblas_sgemm(
                        CblasRowMajor,
                        CblasTrans,
                        CblasTrans,
                        Int32(frameCount),
                        Int32(jointDim),
                        Int32(encDim),
                        1.0,
                        encBase + frameRange.lowerBound,
                        Int32(s1),
                        wBuf.baseAddress!,
                        Int32(encDim),
                        0.0,
                        dstBuf.baseAddress!,
                        Int32(jointDim)
                    )
                }
            }
            return true
        } else if d2 == encDim && s2 == 1 {
            // [1, T, encDim] with contiguous hidden axis:
            // encProj[frameCount, jointDim] = A[frameCount, encDim] @ W_enc^T[encDim, jointDim]
            wEnc.withUnsafeBufferPointer { wBuf in
                workspace.encProj.withUnsafeMutableBufferPointer { dstBuf in
                    cblas_sgemm(
                        CblasRowMajor,
                        CblasNoTrans,
                        CblasTrans,
                        Int32(frameCount),
                        Int32(jointDim),
                        Int32(encDim),
                        1.0,
                        encBase + frameRange.lowerBound * s1,
                        Int32(s1),
                        wBuf.baseAddress!,
                        Int32(encDim),
                        0.0,
                        dstBuf.baseAddress!,
                        Int32(jointDim)
                    )
                }
            }
            return true
        }

        return false
    }

    /// Compute `workspace.decProj = W_pred @ decoderOutput + (bEnc + bPred)`.
    public func projectDecoder(_ decoderOutput: [Float], workspace: Workspace) {
        bCombined.withUnsafeBufferPointer { bBuf in
            workspace.decProj.withUnsafeMutableBufferPointer { dstBuf in
                memcpy(dstBuf.baseAddress!, bBuf.baseAddress!, jointDim * MemoryLayout<Float>.stride)
                wPred.withUnsafeBufferPointer { wBuf in
                    decoderOutput.withUnsafeBufferPointer { dBuf in
                        cblas_sgemv(
                            CblasRowMajor,
                            CblasNoTrans,
                            Int32(jointDim),
                            Int32(predDim),
                            1.0,
                            wBuf.baseAddress!,
                            Int32(predDim),
                            dBuf.baseAddress!,
                            1,
                            1.0,
                            dstBuf.baseAddress!,
                            1
                        )
                    }
                }
            }
        }
    }

    /// Compute output logits for `count` consecutive projected frames starting at `projStartIndex`
    /// (relative to `workspace.encProj`), storing results in `workspace.batchLogits[0..<count * outDim]`.
    public func computeLogitsBatch(
        projStartIndex: Int,
        count: Int,
        workspace: Workspace
    ) {
        let n = min(count, workspace.batchSize)
        guard n > 0 else { return }
        let J = jointDim
        let jLen = vDSP_Length(J)
        var zero: Float = 0.0

        // 1. batchHidden[b] = relu(encProj[projStartIndex + b] + decProj)
        workspace.encProj.withUnsafeBufferPointer { encBuf in
            workspace.decProj.withUnsafeBufferPointer { decBuf in
                workspace.batchHidden.withUnsafeMutableBufferPointer { hidBuf in
                    let encBase = encBuf.baseAddress!
                    let decBase = decBuf.baseAddress!
                    let hidBase = hidBuf.baseAddress!
                    for b in 0..<n {
                        let dst = hidBase + b * J
                        vDSP_vadd(encBase + (projStartIndex + b) * J, 1, decBase, 1, dst, 1, jLen)
                        vDSP_vthres(dst, 1, &zero, dst, 1, jLen)
                    }
                }
            }
        }

        // 2. batchLogits[n, outDim] = batchHidden[n, J] @ W_out^T[J, outDim]
        wOut.withUnsafeBufferPointer { wBuf in
            workspace.batchHidden.withUnsafeBufferPointer { hidBuf in
                workspace.batchLogits.withUnsafeMutableBufferPointer { logBuf in
                    if n == 1 {
                        bOut.withUnsafeBufferPointer { bBuf in
                            memcpy(logBuf.baseAddress!, bBuf.baseAddress!, outDim * MemoryLayout<Float>.stride)
                        }
                        cblas_sgemv(
                            CblasRowMajor,
                            CblasNoTrans,
                            Int32(outDim),
                            Int32(J),
                            1.0,
                            wBuf.baseAddress!,
                            Int32(J),
                            hidBuf.baseAddress!,
                            1,
                            1.0,
                            logBuf.baseAddress!,
                            1
                        )
                    } else {
                        cblas_sgemm(
                            CblasRowMajor,
                            CblasNoTrans,
                            CblasTrans,
                            Int32(n),
                            Int32(outDim),
                            Int32(J),
                            1.0,
                            hidBuf.baseAddress!,
                            Int32(J),
                            wBuf.baseAddress!,
                            Int32(J),
                            0.0,
                            logBuf.baseAddress!,
                            Int32(outDim)
                        )
                    }
                }
            }
        }
    }

    /// Evaluate argmax token (and optional duration bin) for slot `batchSlot` in `workspace.batchLogits`.
    /// When `batchCount > 1`, adds `bOut` to this slot on demand before argmax.
    /// Computes exact softmax probability and optional top-K only when `token != blankId`.
    public func decision(
        atSlot batchSlot: Int,
        batchCount: Int,
        blankId: Int,
        needsTopK: Bool,
        workspace: Workspace
    ) -> (token: Int, probability: Float, durationBin: Int, topKIds: [Int]?, topKLogits: [Float]?) {
        let offset = batchSlot * outDim
        return workspace.batchLogits.withUnsafeMutableBufferPointer { logBuf in
            let row = logBuf.baseAddress! + offset
            if batchCount > 1 {
                bOut.withUnsafeBufferPointer { bBuf in
                    vDSP_vadd(row, 1, bBuf.baseAddress!, 1, row, 1, vDSP_Length(outDim))
                }
            }

            var maxVal: Float = 0
            var maxIdx: vDSP_Length = 0
            vDSP_maxvi(row, 1, &maxVal, &maxIdx, vDSP_Length(vocabSize))
            let token = Int(maxIdx)

            var durationBin = 0
            if numDurations > 0 {
                let durRow = row + vocabSize
                var durMax = durRow[0]
                for d in 1..<numDurations {
                    if durRow[d] > durMax {
                        durMax = durRow[d]
                        durationBin = d
                    }
                }
            }

            guard token != blankId else {
                return (token, 1.0, durationBin, nil, nil)
            }

            let prob = Self.softmaxMaxProb(logits: row, count: vocabSize, maxVal: maxVal, expBuf: &workspace.expBuf)

            var topKIds: [Int]? = nil
            var topKLogits: [Float]? = nil
            if needsTopK {
                let k = min(64, vocabSize)
                var pairs: [(Int, Float)] = []
                pairs.reserveCapacity(k + 1)
                var minKept: Float = -.infinity
                for i in 0..<vocabSize {
                    let v = row[i]
                    if pairs.count < k {
                        pairs.append((i, v))
                        if pairs.count == k {
                            pairs.sort { $0.1 > $1.1 }
                            minKept = pairs[k - 1].1
                        }
                    } else if v > minKept {
                        var pos = k - 1
                        while pos > 0 && v > pairs[pos - 1].1 {
                            pairs[pos] = pairs[pos - 1]
                            pos -= 1
                        }
                        pairs[pos] = (i, v)
                        minKept = pairs[k - 1].1
                    }
                }
                if pairs.count < k { pairs.sort { $0.1 > $1.1 } }
                topKIds = pairs.map(\.0)
                topKLogits = pairs.map(\.1)
            }

            return (token, prob, durationBin, topKIds, topKLogits)
        }
    }

    @inline(__always)
    private static func softmaxMaxProb(
        logits: UnsafePointer<Float>,
        count: Int,
        maxVal: Float,
        expBuf: inout [Float]
    ) -> Float {
        var negMax = -maxVal
        var count32 = Int32(count)
        let lenV = vDSP_Length(count)
        var sumExp: Float = 0
        expBuf.withUnsafeMutableBufferPointer { buf in
            let dst = buf.baseAddress!
            vDSP_vsadd(logits, 1, &negMax, dst, 1, lenV)
            vvexpf(dst, dst, &count32)
            vDSP_sve(dst, 1, &sumExp, lenV)
        }
        return sumExp > 0 ? 1.0 / sumExp : 0
    }
}
