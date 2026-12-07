import Accelerate
@preconcurrency import CoreML
import Darwin
import Foundation
import Metal

/// Native Metal W8A16 dynamic-length Conformer encoder for Cohere Transcribe (`cohere_encoder.mlmodelc`).
///
/// Key optimizations over CoreML `cohere_encoder.mlmodelc`:
/// 1. Zero-copy `mmap` of `weights/weight.bin` (1.8 GB symmetric INT8) into a single shared `MTLBuffer`
///    — eliminates CoreML ANE load/prewarm overhead (~1.5 s -> ~0.07 s) while avoiding CoreML GPU's
///    ~12 GB FP16 weight expansion.
/// 2. Dynamic sequence length: runs strictly on `featureLength` mel frames (`T_enc = ceil(featureLength / 8)`)
///    instead of padding every clip to 3500 mel frames / 438 encoder frames (3x–9x fewer FLOPs on short/medium clips).
/// 3. Uses Apple Silicon `simdgroup_matrix` FP16 Tensor Cores with on-the-fly INT8->FP16 dequantization
///    (~5–6 TFLOPS on M4 Pro) and fused SiLU / 0.5x residual / residual-add epilogues.
/// 4. Outputs `[T_enc, 1024]` directly in a GPU FP16 `MTLBuffer` that feeds straight into
///    `NativeMetalCohereDecoder` without a CPU round-trip.
@available(macOS 14, iOS 17, *)
public final class NativeMetalCohereEncoder: @unchecked Sendable {

    public static let numLayers = 48
    public static let dModel = 1280
    public static let ffnDim = 5120
    public static let numHeads = 8
    public static let headDim = 160
    public static let outDim = 1024
    public static let convKernel = 9
    public static let maxMelFrames = 3_500
    public static let maxEncFrames = 438
    public static let posLen = 875
    public static let posCenter = 437

    struct QuantWeight {
        let dataByteOffset: UInt64
        let scaleFloatOffset: UInt64
    }

    struct PreEncodeOffsets {
        let conv0W: QuantWeight; let conv0B: UInt64
        let conv2W: QuantWeight; let conv2B: UInt64
        let conv3W: QuantWeight; let conv3B: UInt64
        let conv5W: QuantWeight; let conv5B: UInt64
        let conv6W: QuantWeight; let conv6B: UInt64
        let outW: QuantWeight;   let outB: UInt64
    }

    struct LayerOffsets {
        let normFF1W: UInt64; let normFF1B: UInt64
        let ff1L1W: QuantWeight; let ff1L1B: UInt64
        let ff1L2W: QuantWeight; let ff1L2B: UInt64

        let normSAW: UInt64; let normSAB: UInt64
        let saQW: QuantWeight; let saQB: UInt64
        let saKW: QuantWeight; let saKB: UInt64
        let saVW: QuantWeight; let saVB: UInt64
        let posBiasU: UInt64; let posBiasV: UInt64
        let posK: QuantWeight
        let saOutW: QuantWeight; let saOutB: UInt64

        let normConvW: UInt64; let normConvB: UInt64
        let convPW1W: QuantWeight; let convPW1B: UInt64
        let convDWW: QuantWeight; let convDWB: UInt64
        let convPW2W: QuantWeight; let convPW2B: UInt64

        let normFF2W: UInt64; let normFF2B: UInt64
        let ff2L1W: QuantWeight; let ff2L1B: UInt64
        let ff2L2W: QuantWeight; let ff2L2B: UInt64

        let normOutW: UInt64; let normOutB: UInt64
    }

    public let device: MTLDevice
    public let commandQueue: MTLCommandQueue
    private let weightsBuffer: MTLBuffer

    private let psoConv0: MTLComputePipelineState
    private let psoDWConv2D: MTLComputePipelineState
    private let psoFlattenPreEncode: MTLComputePipelineState
    private let psoLNToF16: MTLComputePipelineState
    private let psoLNInplaceF32: MTLComputePipelineState
    private let psoF32ToF16: MTLComputePipelineState
    private let psoGemm: MTLComputePipelineState
    private let psoRelPosAttn: MTLComputePipelineState
    private let psoGLU: MTLComputePipelineState
    private let psoDWConv9SiLU: MTLComputePipelineState

    private let preEncode: PreEncodeOffsets
    private let layers: [LayerOffsets]
    private let projW: QuantWeight
    private let projB: UInt64

    /// Reusable GPU activation buffers sized for up to `maxMelFrames` (3500) / `maxEncFrames` (438).
    public final class Workspace {
        let melShared: MTLBuffer       // [128 * maxMelFrames] Float32 (shared)
        let melSharedPtr: UnsafeMutablePointer<Float>
        let c0Out: MTLBuffer           // [256 * 1750 * 64] Float16 (~57 MB, private)
        let c2Out: MTLBuffer           // [256 * 875 * 32] Float16 (~14 MB, private)
        let c3Out: MTLBuffer           // [256 * 875 * 32] Float16 (~14 MB, private)
        let c5Out: MTLBuffer           // [256 * 438 * 16] Float16 (~3.6 MB, private)
        let c6Out: MTLBuffer           // [256 * 438 * 16] Float16 (~3.6 MB, private)
        let flatPreOut: MTLBuffer      // [438 * 4096] Float16 (~3.6 MB, private)

        let xF32: MTLBuffer            // [438 * 1280] Float32 (~2.2 MB, private)
        let normF16: MTLBuffer         // [438 * 1280] Float16 (~1.1 MB, private)
        let ffnF16: MTLBuffer          // [438 * 5120] Float16 (~4.5 MB, private)
        let qF16: MTLBuffer            // [438 * 1280] Float16
        let kF16: MTLBuffer            // [438 * 1280] Float16
        let vF16: MTLBuffer            // [438 * 1280] Float16
        let attnOutF16: MTLBuffer      // [438 * 1280] Float16
        let pw1F16: MTLBuffer          // [438 * 2560] Float16
        let gluF16: MTLBuffer          // [438 * 1280] Float16
        let dwOutF16: MTLBuffer        // [438 * 1280] Float16
        public let hiddenOutF16: MTLBuffer  // [438 * 1024] Float16 (private; consumed directly by NativeMetalCohereDecoder)

        init(device: MTLDevice) throws {
            func allocShared(_ bytes: Int) throws -> MTLBuffer {
                guard let b = device.makeBuffer(length: bytes, options: .storageModeShared) else {
                    throw CohereAsrError.encodingFailed("Failed to allocate Metal shared buffer (\(bytes) bytes)")
                }
                return b
            }
            func allocPrivate(_ bytes: Int) throws -> MTLBuffer {
                guard let b = device.makeBuffer(length: bytes, options: .storageModePrivate) else {
                    throw CohereAsrError.encodingFailed("Failed to allocate Metal private buffer (\(bytes) bytes)")
                }
                return b
            }

            self.melShared = try allocShared(128 * NativeMetalCohereEncoder.maxMelFrames * 4)
            self.melSharedPtr = melShared.contents().assumingMemoryBound(to: Float.self)
            self.c0Out = try allocPrivate(256 * 1750 * 64 * 2)
            self.c2Out = try allocPrivate(256 * 875 * 32 * 2)
            self.c3Out = try allocPrivate(256 * 875 * 32 * 2)
            self.c5Out = try allocPrivate(256 * 438 * 16 * 2)
            self.c6Out = try allocPrivate(256 * 438 * 16 * 2)
            self.flatPreOut = try allocPrivate(438 * 4096 * 2)

            self.xF32 = try allocPrivate(438 * 1280 * 4)
            self.normF16 = try allocPrivate(438 * 1280 * 2)
            self.ffnF16 = try allocPrivate(438 * 5120 * 2)
            self.qF16 = try allocPrivate(438 * 1280 * 2)
            self.kF16 = try allocPrivate(438 * 1280 * 2)
            self.vF16 = try allocPrivate(438 * 1280 * 2)
            self.attnOutF16 = try allocPrivate(438 * 1280 * 2)
            self.pw1F16 = try allocPrivate(438 * 2560 * 2)
            self.gluF16 = try allocPrivate(438 * 1280 * 2)
            self.dwOutF16 = try allocPrivate(438 * 1280 * 2)
            self.hiddenOutF16 = try allocPrivate(438 * 1024 * 2)
        }
    }

    public func makeWorkspace() throws -> Workspace {
        try Workspace(device: device)
    }

    /// Load `NativeMetalCohereEncoder` from a compiled `cohere_encoder.mlmodelc` (q8).
    /// Returns `nil` if Metal is unavailable or the bundle does not match the expected INT8 schema.
    public static func load(
        from modelDir: URL,
        device existingDevice: MTLDevice? = nil,
        commandQueue existingQueue: MTLCommandQueue? = nil
    ) -> NativeMetalCohereEncoder? {
        guard let device = existingDevice ?? MTLCreateSystemDefaultDevice(),
            let commandQueue = existingQueue ?? device.makeCommandQueue()
        else { return nil }

        let milURL = modelDir.appendingPathComponent("model.mil")
        let weightURL = modelDir.appendingPathComponent("weights/weight.bin")
        guard let milText = try? String(contentsOf: milURL, encoding: .utf8) else { return nil }

        // Parse MIL blob offsets in a single fast line scan.
        let parsed = parseMIL(milText)
        guard parsed.posBiasPairs.count == numLayers * 2,
            parsed.posKs.count == numLayers,
            parsed.dwWeights.count == numLayers,
            parsed.dwBiasNames.count == numLayers
        else { return nil }

        // Zero-copy mmap of weights/weight.bin (1.8 GB INT8, COW private read-only usage).
        let fd = open(weightURL.path, O_RDONLY)
        guard fd >= 0 else { return nil }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_size > 64 else {
            close(fd)
            return nil
        }
        let fileSize = Int(st.st_size)
        let pageSize = Int(getpagesize())
        let mappedLength = ((fileSize + pageSize - 1) / pageSize) * pageSize
        let rawPtr = mmap(nil, mappedLength, PROT_READ | PROT_WRITE, MAP_PRIVATE, fd, 0)
        close(fd)
        guard rawPtr != MAP_FAILED, let basePtr = rawPtr else { return nil }

        func resolveFP32(_ headerOff: Int, expectedCount: Int) -> UInt64? {
            guard let dataOff = validateBlob(
                basePtr: basePtr, fileSize: fileSize, headerOffset: headerOff,
                expectedDType: 2, expectedBytes: expectedCount * 4
            ), (dataOff & 3) == 0 else { return nil }
            return UInt64(dataOff / 4)
        }

        func resolveNamedFP32(_ name: String, expectedCount: Int) -> UInt64? {
            guard let h = parsed.fp32Blobs[name] else { return nil }
            return resolveFP32(h, expectedCount: expectedCount)
        }

        func resolveQuant(_ pair: (data: Int, scale: Int), dataCount: Int, scaleCount: Int) -> QuantWeight? {
            guard let dOff = validateBlob(
                basePtr: basePtr, fileSize: fileSize, headerOffset: pair.data,
                expectedDType: 4, expectedBytes: dataCount
            ),
            let sOff = resolveFP32(pair.scale, expectedCount: scaleCount)
            else { return nil }
            return QuantWeight(dataByteOffset: UInt64(dOff), scaleFloatOffset: sOff)
        }

        func resolveNamedQuant(_ name: String, dataCount: Int, scaleCount: Int) -> QuantWeight? {
            guard let pair = parsed.quantBlobs[name] else { return nil }
            return resolveQuant(pair, dataCount: dataCount, scaleCount: scaleCount)
        }

        guard
            let conv0W = resolveNamedQuant("encoder_pre_encode_conv_0_weight_quantized", dataCount: 256 * 9, scaleCount: 256),
            let conv0B = resolveNamedFP32("encoder_pre_encode_conv_0_bias", expectedCount: 256),
            let conv2W = resolveNamedQuant("encoder_pre_encode_conv_2_weight_quantized", dataCount: 256 * 9, scaleCount: 256),
            let conv2B = resolveNamedFP32("encoder_pre_encode_conv_2_bias", expectedCount: 256),
            let conv3W = resolveNamedQuant("encoder_pre_encode_conv_3_weight_quantized", dataCount: 256 * 256, scaleCount: 256),
            let conv3B = resolveNamedFP32("encoder_pre_encode_conv_3_bias", expectedCount: 256),
            let conv5W = resolveNamedQuant("encoder_pre_encode_conv_5_weight_quantized", dataCount: 256 * 9, scaleCount: 256),
            let conv5B = resolveNamedFP32("encoder_pre_encode_conv_5_bias", expectedCount: 256),
            let conv6W = resolveNamedQuant("encoder_pre_encode_conv_6_weight_quantized", dataCount: 256 * 256, scaleCount: 256),
            let conv6B = resolveNamedFP32("encoder_pre_encode_conv_6_bias", expectedCount: 256),
            let preOutW = resolveNamedQuant("encoder_pre_encode_out_weight_quantized", dataCount: dModel * 4096, scaleCount: dModel),
            let preOutB = resolveNamedFP32("encoder_pre_encode_out_bias", expectedCount: dModel),
            let projW = resolveNamedQuant("encoder_decoder_proj_weight_quantized", dataCount: outDim * dModel, scaleCount: outDim),
            let projB = resolveNamedFP32("encoder_decoder_proj_bias", expectedCount: outDim)
        else {
            munmap(basePtr, mappedLength)
            return nil
        }

        let preEncode = PreEncodeOffsets(
            conv0W: conv0W, conv0B: conv0B,
            conv2W: conv2W, conv2B: conv2B,
            conv3W: conv3W, conv3B: conv3B,
            conv5W: conv5W, conv5B: conv5B,
            conv6W: conv6W, conv6B: conv6B,
            outW: preOutW, outB: preOutB
        )

        var layers: [LayerOffsets] = []
        layers.reserveCapacity(numLayers)
        for l in 0..<numLayers {
            let p = "encoder_layers_\(l)_"
            guard
                let normFF1W = resolveNamedFP32("\(p)norm_feed_forward1_weight", expectedCount: dModel),
                let normFF1B = resolveNamedFP32("\(p)norm_feed_forward1_bias", expectedCount: dModel),
                let ff1L1W = resolveNamedQuant("\(p)feed_forward1_linear1_weight_quantized", dataCount: ffnDim * dModel, scaleCount: ffnDim),
                let ff1L1B = resolveNamedFP32("\(p)feed_forward1_linear1_bias", expectedCount: ffnDim),
                let ff1L2W = resolveNamedQuant("\(p)feed_forward1_linear2_weight_quantized", dataCount: dModel * ffnDim, scaleCount: dModel),
                let ff1L2B = resolveNamedFP32("\(p)feed_forward1_linear2_bias", expectedCount: dModel),

                let normSAW = resolveNamedFP32("\(p)norm_self_att_weight", expectedCount: dModel),
                let normSAB = resolveNamedFP32("\(p)norm_self_att_bias", expectedCount: dModel),
                let saQW = resolveNamedQuant("\(p)self_attn_linear_q_weight_quantized", dataCount: dModel * dModel, scaleCount: dModel),
                let saQB = resolveNamedFP32("\(p)self_attn_linear_q_bias", expectedCount: dModel),
                let saKW = resolveNamedQuant("\(p)self_attn_linear_k_weight_quantized", dataCount: dModel * dModel, scaleCount: dModel),
                let saKB = resolveNamedFP32("\(p)self_attn_linear_k_bias", expectedCount: dModel),
                let saVW = resolveNamedQuant("\(p)self_attn_linear_v_weight_quantized", dataCount: dModel * dModel, scaleCount: dModel),
                let saVB = resolveNamedFP32("\(p)self_attn_linear_v_bias", expectedCount: dModel),
                let posBiasU = resolveFP32(parsed.posBiasPairs[l * 2], expectedCount: dModel),
                let posBiasV = resolveFP32(parsed.posBiasPairs[l * 2 + 1], expectedCount: dModel),
                let posK = resolveQuant(parsed.posKs[l], dataCount: dModel * posLen, scaleCount: posLen),
                let saOutW = resolveNamedQuant("\(p)self_attn_linear_out_weight_quantized", dataCount: dModel * dModel, scaleCount: dModel),
                let saOutB = resolveNamedFP32("\(p)self_attn_linear_out_bias", expectedCount: dModel),

                let normConvW = resolveNamedFP32("\(p)norm_conv_weight", expectedCount: dModel),
                let normConvB = resolveNamedFP32("\(p)norm_conv_bias", expectedCount: dModel),
                let convPW1W = resolveNamedQuant("\(p)conv_pointwise_conv1_weight_quantized", dataCount: 2 * dModel * dModel, scaleCount: 2 * dModel),
                let convPW1B = resolveNamedFP32("\(p)conv_pointwise_conv1_bias", expectedCount: 2 * dModel),
                let convDWW = resolveQuant(parsed.dwWeights[l], dataCount: dModel * convKernel, scaleCount: dModel),
                let convDWB = resolveNamedFP32(parsed.dwBiasNames[l], expectedCount: dModel),
                let convPW2W = resolveNamedQuant("\(p)conv_pointwise_conv2_weight_quantized", dataCount: dModel * dModel, scaleCount: dModel),
                let convPW2B = resolveNamedFP32("\(p)conv_pointwise_conv2_bias", expectedCount: dModel),

                let normFF2W = resolveNamedFP32("\(p)norm_feed_forward2_weight", expectedCount: dModel),
                let normFF2B = resolveNamedFP32("\(p)norm_feed_forward2_bias", expectedCount: dModel),
                let ff2L1W = resolveNamedQuant("\(p)feed_forward2_linear1_weight_quantized", dataCount: ffnDim * dModel, scaleCount: ffnDim),
                let ff2L1B = resolveNamedFP32("\(p)feed_forward2_linear1_bias", expectedCount: ffnDim),
                let ff2L2W = resolveNamedQuant("\(p)feed_forward2_linear2_weight_quantized", dataCount: dModel * ffnDim, scaleCount: dModel),
                let ff2L2B = resolveNamedFP32("\(p)feed_forward2_linear2_bias", expectedCount: dModel),

                let normOutW = resolveNamedFP32("\(p)norm_out_weight", expectedCount: dModel),
                let normOutB = resolveNamedFP32("\(p)norm_out_bias", expectedCount: dModel)
            else {
                munmap(basePtr, mappedLength)
                return nil
            }
            layers.append(
                LayerOffsets(
                    normFF1W: normFF1W, normFF1B: normFF1B,
                    ff1L1W: ff1L1W, ff1L1B: ff1L1B,
                    ff1L2W: ff1L2W, ff1L2B: ff1L2B,
                    normSAW: normSAW, normSAB: normSAB,
                    saQW: saQW, saQB: saQB,
                    saKW: saKW, saKB: saKB,
                    saVW: saVW, saVB: saVB,
                    posBiasU: posBiasU, posBiasV: posBiasV,
                    posK: posK,
                    saOutW: saOutW, saOutB: saOutB,
                    normConvW: normConvW, normConvB: normConvB,
                    convPW1W: convPW1W, convPW1B: convPW1B,
                    convDWW: convDWW, convDWB: convDWB,
                    convPW2W: convPW2W, convPW2B: convPW2B,
                    normFF2W: normFF2W, normFF2B: normFF2B,
                    ff2L1W: ff2L1W, ff2L1B: ff2L1B,
                    ff2L2W: ff2L2W, ff2L2B: ff2L2B,
                    normOutW: normOutW, normOutB: normOutB
                )
            )
        }

        // Wrap mmap'd weight.bin in a zero-copy MTLBuffer.
        guard let weightsBuffer = device.makeBuffer(
            bytesNoCopy: basePtr,
            length: mappedLength,
            options: .storageModeShared,
            deallocator: { ptr, len in munmap(ptr, len) }
        ) else {
            munmap(basePtr, mappedLength)
            return nil
        }

        let compileOptions = MTLCompileOptions()
        compileOptions.fastMathEnabled = false
        guard let library = try? device.makeLibrary(source: Self.metalSource, options: compileOptions) else {
            return nil
        }

        func makePSO(_ name: String) -> MTLComputePipelineState? {
            guard let fn = library.makeFunction(name: name) else { return nil }
            return try? device.makeComputePipelineState(function: fn)
        }

        guard
            let psoConv0 = makePSO("cohere_enc_conv0"),
            let psoDWConv2D = makePSO("cohere_enc_dwconv2d_s2"),
            let psoFlattenPreEncode = makePSO("cohere_enc_flatten_pre"),
            let psoLNToF16 = makePSO("cohere_enc_ln_to_f16"),
            let psoLNInplaceF32 = makePSO("cohere_enc_ln_inplace_f32"),
            let psoF32ToF16 = makePSO("cohere_enc_f32_to_f16"),
            let psoGemm = makePSO("cohere_enc_w8a16_gemm"),
            let psoRelPosAttn = makePSO("cohere_enc_relpos_attn"),
            let psoGLU = makePSO("cohere_enc_glu"),
            let psoDWConv9SiLU = makePSO("cohere_enc_dwconv9_silu")
        else { return nil }

        return NativeMetalCohereEncoder(
            device: device,
            commandQueue: commandQueue,
            weightsBuffer: weightsBuffer,
            psoConv0: psoConv0,
            psoDWConv2D: psoDWConv2D,
            psoFlattenPreEncode: psoFlattenPreEncode,
            psoLNToF16: psoLNToF16,
            psoLNInplaceF32: psoLNInplaceF32,
            psoF32ToF16: psoF32ToF16,
            psoGemm: psoGemm,
            psoRelPosAttn: psoRelPosAttn,
            psoGLU: psoGLU,
            psoDWConv9SiLU: psoDWConv9SiLU,
            preEncode: preEncode,
            layers: layers,
            projW: projW,
            projB: projB
        )
    }

    private init(
        device: MTLDevice,
        commandQueue: MTLCommandQueue,
        weightsBuffer: MTLBuffer,
        psoConv0: MTLComputePipelineState,
        psoDWConv2D: MTLComputePipelineState,
        psoFlattenPreEncode: MTLComputePipelineState,
        psoLNToF16: MTLComputePipelineState,
        psoLNInplaceF32: MTLComputePipelineState,
        psoF32ToF16: MTLComputePipelineState,
        psoGemm: MTLComputePipelineState,
        psoRelPosAttn: MTLComputePipelineState,
        psoGLU: MTLComputePipelineState,
        psoDWConv9SiLU: MTLComputePipelineState,
        preEncode: PreEncodeOffsets,
        layers: [LayerOffsets],
        projW: QuantWeight,
        projB: UInt64
    ) {
        self.device = device
        self.commandQueue = commandQueue
        self.weightsBuffer = weightsBuffer
        self.psoConv0 = psoConv0
        self.psoDWConv2D = psoDWConv2D
        self.psoFlattenPreEncode = psoFlattenPreEncode
        self.psoLNToF16 = psoLNToF16
        self.psoLNInplaceF32 = psoLNInplaceF32
        self.psoF32ToF16 = psoF32ToF16
        self.psoGemm = psoGemm
        self.psoRelPosAttn = psoRelPosAttn
        self.psoGLU = psoGLU
        self.psoDWConv9SiLU = psoDWConv9SiLU
        self.preEncode = preEncode
        self.layers = layers
        self.projW = projW
        self.projB = projB
    }

    // MARK: - Dynamic-Length Encode

    /// Encode `melArray` (`[1, 128, fixedFrames]` Float32, valid frames `0..<featureLength`) into
    /// `workspace.hiddenOutF16` (`[encFrames, 1024]` Float16).
    ///
    /// Returns `encFrames` (`ceil(featureLength / 8)`). If `waitUntilCompleted` is `false`,
    /// commits asynchronously so a subsequent `NativeMetalCohereDecoder` submission on the same
    /// `commandQueue` pipelines without a CPU stall.
    @discardableResult
    public func encode(
        melArray: MLMultiArray,
        featureLength: Int,
        workspace: Workspace,
        waitUntilCompleted: Bool = false
    ) throws -> Int {
        let L0 = max(1, min(featureLength, Self.maxMelFrames))
        let L1 = (L0 + 1) / 2
        let L2 = (L1 + 1) / 2
        let L3 = (L2 + 1) / 2  // exact valid encoder frames

        // Copy only the valid [128, L0] mel slice into shared GPU staging buffer (row-major [128, L0]).
        let srcPtr = melArray.dataPointer.assumingMemoryBound(to: Float.self)
        let rowStride = melArray.strides[1].intValue
        for m in 0..<128 {
            memcpy(
                workspace.melSharedPtr + m * L0,
                srcPtr + m * rowStride,
                L0 * MemoryLayout<Float>.stride
            )
        }

        guard let cmdBuf = commandQueue.makeCommandBuffer(),
            let enc = cmdBuf.makeComputeCommandEncoder()
        else {
            throw CohereAsrError.encodingFailed("Failed to create Metal command buffer for Cohere encoder")
        }

        struct Conv0Params {
            var wOff: UInt64
            var sOff: UInt64
            var bOff: UInt64
            var L0: UInt32
            var L1: UInt32
        }
        struct DWConv2DParams {
            var wOff: UInt64
            var sOff: UInt64
            var bOff: UInt64
            var Hin: UInt32
            var Win: UInt32
            var Hout: UInt32
            var Wout: UInt32
        }
        struct FlattenParams {
            var L3: UInt32
            var pad: UInt32
        }
        struct LNParams {
            var wOff: UInt64
            var bOff: UInt64
            var T: UInt32
            var pad: UInt32
        }
        struct GemmParams {
            var wOff: UInt64
            var sOff: UInt64
            var bOff: UInt64
            var M: UInt32
            var N: UInt32
            var K: UInt32
            var mode: UInt32  // 0=store f16, 1=silu f16, 2=store f32, 3=add f32, 4=add 0.5*val f32
        }
        struct AttnParams {
            var posUOff: UInt64
            var posVOff: UInt64
            var posKWOff: UInt64
            var posKSOff: UInt64
            var T: UInt32
            var pad: UInt32
        }
        struct DWConv9Params {
            var wOff: UInt64
            var sOff: UInt64
            var bOff: UInt64
            var T: UInt32
            var pad: UInt32
        }

        let tg128 = MTLSize(width: 128, height: 1, depth: 1)
        let tg256 = MTLSize(width: 256, height: 1, depth: 1)

        // Helper for W8A16 GEMM dispatch (tile 32x32x32, 128 threads/TG)
        func dispatchGemm(
            A: MTLBuffer,
            W: QuantWeight,
            B: UInt64,
            outF16: MTLBuffer,
            outF32: MTLBuffer,
            M: Int, N: Int, K: Int, mode: UInt32
        ) {
            enc.setComputePipelineState(psoGemm)
            enc.setBuffer(A, offset: 0, index: 0)
            enc.setBuffer(weightsBuffer, offset: 0, index: 1)
            enc.setBuffer(outF16, offset: 0, index: 2)
            enc.setBuffer(outF32, offset: 0, index: 3)
            var gp = GemmParams(
                wOff: W.dataByteOffset, sOff: W.scaleFloatOffset, bOff: B,
                M: UInt32(M), N: UInt32(N), K: UInt32(K), mode: mode
            )
            enc.setBytes(&gp, length: MemoryLayout<GemmParams>.stride, index: 4)
            let grid = MTLSize(width: (N + 31) / 32, height: (M + 31) / 32, depth: 1)
            enc.dispatchThreadgroups(grid, threadsPerThreadgroup: tg128)
        }

        // === 1. Pre-encode 2D Conv Subsampling (8x) ===
        // conv_0: [128, L0] -> [256, L1, 64] + ReLU
        enc.setComputePipelineState(psoConv0)
        enc.setBuffer(workspace.melShared, offset: 0, index: 0)
        enc.setBuffer(weightsBuffer, offset: 0, index: 1)
        enc.setBuffer(workspace.c0Out, offset: 0, index: 2)
        var c0P = Conv0Params(
            wOff: preEncode.conv0W.dataByteOffset, sOff: preEncode.conv0W.scaleFloatOffset, bOff: preEncode.conv0B,
            L0: UInt32(L0), L1: UInt32(L1)
        )
        enc.setBytes(&c0P, length: MemoryLayout<Conv0Params>.stride, index: 3)
        enc.dispatchThreadgroups(
            MTLSize(width: (256 * L1 * 64 + 255) / 256, height: 1, depth: 1),
            threadsPerThreadgroup: tg256
        )

        // conv_2: DWConv2d stride 2 [256, L1, 64] -> [256, L2, 32]
        enc.setComputePipelineState(psoDWConv2D)
        enc.setBuffer(workspace.c0Out, offset: 0, index: 0)
        enc.setBuffer(weightsBuffer, offset: 0, index: 1)
        enc.setBuffer(workspace.c2Out, offset: 0, index: 2)
        var c2P = DWConv2DParams(
            wOff: preEncode.conv2W.dataByteOffset, sOff: preEncode.conv2W.scaleFloatOffset, bOff: preEncode.conv2B,
            Hin: UInt32(L1), Win: 64, Hout: UInt32(L2), Wout: 32
        )
        enc.setBytes(&c2P, length: MemoryLayout<DWConv2DParams>.stride, index: 3)
        enc.dispatchThreadgroups(
            MTLSize(width: (256 * L2 * 32 + 255) / 256, height: 1, depth: 1),
            threadsPerThreadgroup: tg256
        )

        // conv_3: PWConv2d 1x1 [L2*32, 256] @ [256, 256]^T + ReLU via simdgroup_matrix GEMM
        dispatchGemm(
            A: workspace.c2Out, W: preEncode.conv3W, B: preEncode.conv3B,
            outF16: workspace.c3Out, outF32: workspace.xF32,
            M: L2 * 32, N: 256, K: 256, mode: 5
        )

        // conv_5: DWConv2d stride 2 [L2, 32, 256] -> [L3, 16, 256]
        enc.setComputePipelineState(psoDWConv2D)
        enc.setBuffer(workspace.c3Out, offset: 0, index: 0)
        enc.setBuffer(weightsBuffer, offset: 0, index: 1)
        enc.setBuffer(workspace.c5Out, offset: 0, index: 2)
        var c5P = DWConv2DParams(
            wOff: preEncode.conv5W.dataByteOffset, sOff: preEncode.conv5W.scaleFloatOffset, bOff: preEncode.conv5B,
            Hin: UInt32(L2), Win: 32, Hout: UInt32(L3), Wout: 16
        )
        enc.setBytes(&c5P, length: MemoryLayout<DWConv2DParams>.stride, index: 3)
        enc.dispatchThreadgroups(
            MTLSize(width: (256 * L3 * 16 + 255) / 256, height: 1, depth: 1),
            threadsPerThreadgroup: tg256
        )

        // conv_6: PWConv2d 1x1 [L3*16, 256] @ [256, 256]^T + ReLU via simdgroup_matrix GEMM
        dispatchGemm(
            A: workspace.c5Out, W: preEncode.conv6W, B: preEncode.conv6B,
            outF16: workspace.c6Out, outF32: workspace.xF32,
            M: L3 * 16, N: 256, K: 256, mode: 5
        )

        // Flatten [256, L3, 16] -> [L3, 4096]
        enc.setComputePipelineState(psoFlattenPreEncode)
        enc.setBuffer(workspace.c6Out, offset: 0, index: 0)
        enc.setBuffer(workspace.flatPreOut, offset: 0, index: 1)
        var flP = FlattenParams(L3: UInt32(L3), pad: 0)
        enc.setBytes(&flP, length: MemoryLayout<FlattenParams>.stride, index: 2)
        enc.dispatchThreadgroups(
            MTLSize(width: (L3 * 4096 + 255) / 256, height: 1, depth: 1),
            threadsPerThreadgroup: tg256
        )

        // pre_encode_out: [L3, 4096] -> xF32 [L3, 1280]
        dispatchGemm(
            A: workspace.flatPreOut, W: preEncode.outW, B: preEncode.outB,
            outF16: workspace.normF16, outF32: workspace.xF32,
            M: L3, N: Self.dModel, K: 4096, mode: 2
        )

        // === 2. 48 Conformer Layers ===
        let lnGrid = MTLSize(width: L3, height: 1, depth: 1)
        let attnGrid = MTLSize(width: L3, height: Self.numHeads, depth: 1)
        let gluGrid = MTLSize(width: (L3 * Self.dModel + 255) / 256, height: 1, depth: 1)

        for l in 0..<Self.numLayers {
            let layer = layers[l]

            // -- Block 1: FFN1 (0.5x Macaron) --
            enc.setComputePipelineState(psoLNToF16)
            enc.setBuffer(workspace.xF32, offset: 0, index: 0)
            enc.setBuffer(weightsBuffer, offset: 0, index: 1)
            enc.setBuffer(workspace.normF16, offset: 0, index: 2)
            var lnP = LNParams(wOff: layer.normFF1W, bOff: layer.normFF1B, T: UInt32(L3), pad: 0)
            enc.setBytes(&lnP, length: MemoryLayout<LNParams>.stride, index: 3)
            enc.dispatchThreadgroups(lnGrid, threadsPerThreadgroup: tg256)

            dispatchGemm(
                A: workspace.normF16, W: layer.ff1L1W, B: layer.ff1L1B,
                outF16: workspace.ffnF16, outF32: workspace.xF32,
                M: L3, N: Self.ffnDim, K: Self.dModel, mode: 1
            )
            dispatchGemm(
                A: workspace.ffnF16, W: layer.ff1L2W, B: layer.ff1L2B,
                outF16: workspace.normF16, outF32: workspace.xF32,
                M: L3, N: Self.dModel, K: Self.ffnDim, mode: 4
            )

            // -- Block 2: RelPos Multi-Head Self-Attention --
            enc.setComputePipelineState(psoLNToF16)
            enc.setBuffer(workspace.xF32, offset: 0, index: 0)
            enc.setBuffer(weightsBuffer, offset: 0, index: 1)
            enc.setBuffer(workspace.normF16, offset: 0, index: 2)
            lnP = LNParams(wOff: layer.normSAW, bOff: layer.normSAB, T: UInt32(L3), pad: 0)
            enc.setBytes(&lnP, length: MemoryLayout<LNParams>.stride, index: 3)
            enc.dispatchThreadgroups(lnGrid, threadsPerThreadgroup: tg256)

            dispatchGemm(
                A: workspace.normF16, W: layer.saQW, B: layer.saQB,
                outF16: workspace.qF16, outF32: workspace.xF32,
                M: L3, N: Self.dModel, K: Self.dModel, mode: 0
            )
            dispatchGemm(
                A: workspace.normF16, W: layer.saKW, B: layer.saKB,
                outF16: workspace.kF16, outF32: workspace.xF32,
                M: L3, N: Self.dModel, K: Self.dModel, mode: 0
            )
            dispatchGemm(
                A: workspace.normF16, W: layer.saVW, B: layer.saVB,
                outF16: workspace.vF16, outF32: workspace.xF32,
                M: L3, N: Self.dModel, K: Self.dModel, mode: 0
            )

            enc.setComputePipelineState(psoRelPosAttn)
            enc.setBuffer(workspace.qF16, offset: 0, index: 0)
            enc.setBuffer(workspace.kF16, offset: 0, index: 1)
            enc.setBuffer(workspace.vF16, offset: 0, index: 2)
            enc.setBuffer(weightsBuffer, offset: 0, index: 3)
            enc.setBuffer(workspace.attnOutF16, offset: 0, index: 4)
            var ap = AttnParams(
                posUOff: layer.posBiasU, posVOff: layer.posBiasV,
                posKWOff: layer.posK.dataByteOffset, posKSOff: layer.posK.scaleFloatOffset,
                T: UInt32(L3), pad: 0
            )
            enc.setBytes(&ap, length: MemoryLayout<AttnParams>.stride, index: 5)
            enc.dispatchThreadgroups(attnGrid, threadsPerThreadgroup: MTLSize(width: 160, height: 1, depth: 1))

            dispatchGemm(
                A: workspace.attnOutF16, W: layer.saOutW, B: layer.saOutB,
                outF16: workspace.normF16, outF32: workspace.xF32,
                M: L3, N: Self.dModel, K: Self.dModel, mode: 3
            )

            // -- Block 3: Convolution Module (PW1 -> GLU -> DWConv9 -> SiLU -> PW2) --
            enc.setComputePipelineState(psoLNToF16)
            enc.setBuffer(workspace.xF32, offset: 0, index: 0)
            enc.setBuffer(weightsBuffer, offset: 0, index: 1)
            enc.setBuffer(workspace.normF16, offset: 0, index: 2)
            lnP = LNParams(wOff: layer.normConvW, bOff: layer.normConvB, T: UInt32(L3), pad: 0)
            enc.setBytes(&lnP, length: MemoryLayout<LNParams>.stride, index: 3)
            enc.dispatchThreadgroups(lnGrid, threadsPerThreadgroup: tg256)

            dispatchGemm(
                A: workspace.normF16, W: layer.convPW1W, B: layer.convPW1B,
                outF16: workspace.pw1F16, outF32: workspace.xF32,
                M: L3, N: 2 * Self.dModel, K: Self.dModel, mode: 0
            )

            enc.setComputePipelineState(psoGLU)
            enc.setBuffer(workspace.pw1F16, offset: 0, index: 0)
            enc.setBuffer(workspace.gluF16, offset: 0, index: 1)
            var tU32 = UInt32(L3)
            enc.setBytes(&tU32, length: MemoryLayout<UInt32>.stride, index: 2)
            enc.dispatchThreadgroups(gluGrid, threadsPerThreadgroup: tg256)

            enc.setComputePipelineState(psoDWConv9SiLU)
            enc.setBuffer(workspace.gluF16, offset: 0, index: 0)
            enc.setBuffer(weightsBuffer, offset: 0, index: 1)
            enc.setBuffer(workspace.dwOutF16, offset: 0, index: 2)
            var dwP = DWConv9Params(
                wOff: layer.convDWW.dataByteOffset, sOff: layer.convDWW.scaleFloatOffset, bOff: layer.convDWB,
                T: UInt32(L3), pad: 0
            )
            enc.setBytes(&dwP, length: MemoryLayout<DWConv9Params>.stride, index: 3)
            enc.dispatchThreadgroups(gluGrid, threadsPerThreadgroup: tg256)

            dispatchGemm(
                A: workspace.dwOutF16, W: layer.convPW2W, B: layer.convPW2B,
                outF16: workspace.normF16, outF32: workspace.xF32,
                M: L3, N: Self.dModel, K: Self.dModel, mode: 3
            )

            // -- Block 4: FFN2 (0.5x Macaron) --
            enc.setComputePipelineState(psoLNToF16)
            enc.setBuffer(workspace.xF32, offset: 0, index: 0)
            enc.setBuffer(weightsBuffer, offset: 0, index: 1)
            enc.setBuffer(workspace.normF16, offset: 0, index: 2)
            lnP = LNParams(wOff: layer.normFF2W, bOff: layer.normFF2B, T: UInt32(L3), pad: 0)
            enc.setBytes(&lnP, length: MemoryLayout<LNParams>.stride, index: 3)
            enc.dispatchThreadgroups(lnGrid, threadsPerThreadgroup: tg256)

            dispatchGemm(
                A: workspace.normF16, W: layer.ff2L1W, B: layer.ff2L1B,
                outF16: workspace.ffnF16, outF32: workspace.xF32,
                M: L3, N: Self.ffnDim, K: Self.dModel, mode: 1
            )
            dispatchGemm(
                A: workspace.ffnF16, W: layer.ff2L2W, B: layer.ff2L2B,
                outF16: workspace.normF16, outF32: workspace.xF32,
                M: L3, N: Self.dModel, K: Self.ffnDim, mode: 4
            )

            // -- Block 5: NormOut --
            if l < Self.numLayers - 1 {
                enc.setComputePipelineState(psoLNInplaceF32)
                enc.setBuffer(workspace.xF32, offset: 0, index: 0)
                enc.setBuffer(weightsBuffer, offset: 0, index: 1)
                lnP = LNParams(wOff: layer.normOutW, bOff: layer.normOutB, T: UInt32(L3), pad: 0)
                enc.setBytes(&lnP, length: MemoryLayout<LNParams>.stride, index: 2)
                enc.dispatchThreadgroups(lnGrid, threadsPerThreadgroup: tg256)
            } else {
                // Last layer: NormOut directly into normF16 for final projection!
                enc.setComputePipelineState(psoLNToF16)
                enc.setBuffer(workspace.xF32, offset: 0, index: 0)
                enc.setBuffer(weightsBuffer, offset: 0, index: 1)
                enc.setBuffer(workspace.normF16, offset: 0, index: 2)
                lnP = LNParams(wOff: layer.normOutW, bOff: layer.normOutB, T: UInt32(L3), pad: 0)
                enc.setBytes(&lnP, length: MemoryLayout<LNParams>.stride, index: 3)
                enc.dispatchThreadgroups(lnGrid, threadsPerThreadgroup: tg256)
            }
        }

        // === 3. Final Projection [L3, 1280] -> hiddenOutF16 [L3, 1024] ===
        dispatchGemm(
            A: workspace.normF16, W: projW, B: projB,
            outF16: workspace.hiddenOutF16, outF32: workspace.xF32,
            M: L3, N: Self.outDim, K: Self.dModel, mode: 0
        )

        enc.endEncoding()
        cmdBuf.commit()
        if waitUntilCompleted {
            cmdBuf.waitUntilCompleted()
            if let err = cmdBuf.error {
                throw CohereAsrError.encodingFailed("Metal Cohere encoder failed: \(err.localizedDescription)")
            }
        }
        return L3
    }

    // MARK: - MIL Parsing & Blob Validation

    private struct ParsedMIL {
        var fp32Blobs: [String: Int] = [:]
        var quantBlobs: [String: (data: Int, scale: Int)] = [:]
        var posBiasPairs: [Int] = []          // 96 header offsets (u, v per layer)
        var posKs: [(data: Int, scale: Int)] = []   // 48 (data, scale) pairs
        var dwWeights: [(data: Int, scale: Int)] = [] // 48 (data, scale) pairs
        var dwBiasNames: [String] = []        // 48 bias tensor names
    }

    private static func parseMIL(_ milText: String) -> ParsedMIL {
        var out = ParsedMIL()
        out.fp32Blobs.reserveCapacity(700)
        out.quantBlobs.reserveCapacity(700)
        out.posBiasPairs.reserveCapacity(96)
        out.posKs.reserveCapacity(48)
        out.dwWeights.reserveCapacity(48)
        out.dwBiasNames.reserveCapacity(48)

        for rawLine in milText.split(separator: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.contains("BLOBFILE") {
                guard let eqIdx = line.firstIndex(of: "=") else { continue }
                let lhs = line[..<eqIdx]
                guard let gtIdx = lhs.lastIndex(of: ">") else { continue }
                let name = lhs[lhs.index(after: gtIdx)...].trimmingCharacters(in: .whitespaces)

                if line.contains("constexpr_blockwise_shift_scale") {
                    let offs = extractUInt64Offsets(in: line)
                    guard offs.count == 2 else { continue }
                    let pair = (data: offs[0], scale: offs[1])
                    out.quantBlobs[name] = pair
                    if lhs.contains("[1, 8, 160, 875]") {
                        out.posKs.append(pair)
                    } else if lhs.contains("[1280, 1, 9]") {
                        out.dwWeights.append(pair)
                    }
                } else {
                    let offs = extractUInt64Offsets(in: line)
                    guard let off = offs.first else { continue }
                    out.fp32Blobs[name] = off
                    if lhs.contains("[1, 8, 1, 160]") {
                        out.posBiasPairs.append(off)
                    }
                }
            } else if line.contains("= conv(bias = "), !line.contains("pointwise"), !line.contains("pre_encode") {
                // Depthwise 1D conv inside each Conformer layer: conv(bias = const_XXX, ...)
                if let r = line.range(of: "conv(bias = ") {
                    let after = line[r.upperBound...]
                    if let comma = after.firstIndex(of: ",") {
                        out.dwBiasNames.append(String(after[..<comma]))
                    }
                }
            }
        }
        return out
    }

    private static func extractUInt64Offsets(in line: String) -> [Int] {
        var results: [Int] = []
        var searchStart = line.startIndex
        while let r = line.range(of: "offset = uint64(", range: searchStart..<line.endIndex) {
            let after = r.upperBound
            guard let close = line[after...].firstIndex(of: ")") else { break }
            if let v = Int(line[after..<close]) {
                results.append(v)
            }
            searchStart = line.index(after: close)
        }
        return results
    }

    private static func validateBlob(
        basePtr: UnsafeMutableRawPointer,
        fileSize: Int,
        headerOffset: Int,
        expectedDType: UInt32,
        expectedBytes: Int
    ) -> Int? {
        guard headerOffset >= 0, headerOffset + 64 <= fileSize else { return nil }
        let magic = basePtr.loadUnaligned(fromByteOffset: headerOffset, as: UInt32.self)
        guard magic == 0xDEADBEEF else { return nil }
        let dtype = basePtr.loadUnaligned(fromByteOffset: headerOffset + 4, as: UInt32.self)
        guard dtype == expectedDType else { return nil }
        let sizeInBytes = Int(basePtr.loadUnaligned(fromByteOffset: headerOffset + 8, as: UInt64.self))
        let dataOffset = Int(basePtr.loadUnaligned(fromByteOffset: headerOffset + 16, as: UInt64.self))
        guard sizeInBytes == expectedBytes,
            dataOffset >= 0,
            dataOffset + sizeInBytes <= fileSize
        else { return nil }
        return dataOffset
    }

    // MARK: - Embedded Metal Shaders

    private static let metalSource = """
    #include <metal_stdlib>
    #include <metal_simdgroup_matrix>
    using namespace metal;

    constant float LN_EPS = 1.0e-5f;
    constant float ATTN_SCALE = 0.07905694150420949f; // 1 / sqrt(160)

    struct Conv0Params {
        uint64_t wOff;
        uint64_t sOff;
        uint64_t bOff;
        uint L0;
        uint L1;
    };

    // Input mel: [128, L0] float (row-major: m * L0 + t).
    // Output c0: [L1, 64, 256] half (channel-last: (t * 64 + f) * 256 + c).
    // W: [256, 1, 3, 3] int8, scale: [256] float, bias: [256] float. Stride=(2,2), Pad=(1,1), ReLU.
    kernel void cohere_enc_conv0(
        device const float* mel [[buffer(0)]],
        device const char* weights [[buffer(1)]],
        device half* out [[buffer(2)]],
        constant Conv0Params& p [[buffer(3)]],
        uint gid [[thread_position_in_grid]]
    ) {
        uint total = p.L1 * 64u * 256u;
        if (gid >= total) return;
        uint c = gid & 255u;
        uint rem = gid >> 8;
        uint f = rem & 63u;
        uint t = rem >> 6;

        device const char* w = weights + p.wOff + uint64_t(c) * 9ull;
        device const float* fWeights = (device const float*)weights;
        float sc = fWeights[p.sOff + c];
        float acc = 0.0f;

        int tBase = int(t) * 2 - 1;
        int fBase = int(f) * 2 - 1;
        for (int kt = 0; kt < 3; ++kt) {
            int ti = tBase + kt;
            if (ti < 0 || ti >= int(p.L0)) continue;
            for (int kf = 0; kf < 3; ++kf) {
                int fi = fBase + kf;
                if (fi < 0 || fi >= 128) continue;
                float x = mel[uint(fi) * p.L0 + uint(ti)];
                acc = fma(x, float(w[kt * 3 + kf]), acc);
            }
        }
        float val = acc * sc + fWeights[p.bOff + c];
        out[gid] = half(max(0.0f, val));
    }

    struct DWConv2DParams {
        uint64_t wOff;
        uint64_t sOff;
        uint64_t bOff;
        uint Hin;
        uint Win;
        uint Hout;
        uint Wout;
    };

    // Depthwise 3x3 stride (2,2) pad (1,1), groups=256. Channel-last [H, W, 256] -> [Hout, Wout, 256].
    kernel void cohere_enc_dwconv2d_s2(
        device const half* inp [[buffer(0)]],
        device const char* weights [[buffer(1)]],
        device half* out [[buffer(2)]],
        constant DWConv2DParams& p [[buffer(3)]],
        uint gid [[thread_position_in_grid]]
    ) {
        uint total = p.Hout * p.Wout * 256u;
        if (gid >= total) return;
        uint c = gid & 255u;
        uint rem = gid >> 8;
        uint f = rem % p.Wout;
        uint t = rem / p.Wout;

        device const char* w = weights + p.wOff + uint64_t(c) * 9ull;
        device const float* fWeights = (device const float*)weights;
        float sc = fWeights[p.sOff + c];

        float acc = 0.0f;
        int tBase = int(t) * 2 - 1;
        int fBase = int(f) * 2 - 1;
        for (int kt = 0; kt < 3; ++kt) {
            int ti = tBase + kt;
            if (ti < 0 || ti >= int(p.Hin)) continue;
            for (int kf = 0; kf < 3; ++kf) {
                int fi = fBase + kf;
                if (fi < 0 || fi >= int(p.Win)) continue;
                uint64_t idx = (uint64_t(uint(ti) * p.Win + uint(fi)) << 8) + c;
                acc = fma(float(inp[idx]), float(w[kt * 3 + kf]), acc);
            }
        }
        out[gid] = half(acc * sc + fWeights[p.bOff + c]);
    }

    struct FlattenParams {
        uint L3;
        uint pad;
    };

    // Transpose [L3, 16, 256] (channel-last) -> [L3, 256, 16] = [L3, 4096] half
    kernel void cohere_enc_flatten_pre(
        device const half* inp [[buffer(0)]],
        device half* out [[buffer(1)]],
        constant FlattenParams& p [[buffer(2)]],
        uint gid [[thread_position_in_grid]]
    ) {
        uint total = p.L3 * 4096u;
        if (gid >= total) return;
        uint col = gid & 4095u;
        uint t = gid >> 12;
        uint c = col >> 4;
        uint f = col & 15u;
        out[gid] = inp[((t * 16u + f) << 8) + c];
    }

    struct LNParams {
        uint64_t wOff;
        uint64_t bOff;
        uint T;
        uint pad;
    };

    // LayerNorm over D=1280: 256 threads per TG (5 elements per thread), grid = (T, 1, 1).
    kernel void cohere_enc_ln_to_f16(
        device const float* x [[buffer(0)]],
        device const char* weights [[buffer(1)]],
        device half* out [[buffer(2)]],
        constant LNParams& p [[buffer(3)]],
        uint t [[threadgroup_position_in_grid]],
        uint tid [[thread_index_in_threadgroup]],
        uint sg [[simdgroup_index_in_threadgroup]],
        uint lane [[thread_index_in_simdgroup]]
    ) {
        device const float* xRow = x + uint64_t(t) * 1280ull;
        device const float* fW = (device const float*)weights;
        device const float* gamma = fW + p.wOff;
        device const float* beta = fW + p.bOff;

        float v[5];
        float s = 0.0f;
        for (uint k = 0; k < 5u; ++k) {
            uint d = tid + k * 256u;
            v[k] = xRow[d];
            s += v[k];
        }

        threadgroup float sgSum[8];
        threadgroup float sgSq[8];
        float sSum = simd_sum(s);
        if (lane == 0) sgSum[sg] = sSum;
        threadgroup_barrier(mem_flags::mem_threadgroup);
        float mean = (sgSum[0] + sgSum[1] + sgSum[2] + sgSum[3] + sgSum[4] + sgSum[5] + sgSum[6] + sgSum[7]) * (1.0f / 1280.0f);

        float sq = 0.0f;
        for (uint k = 0; k < 5u; ++k) {
            v[k] -= mean;
            sq = fma(v[k], v[k], sq);
        }
        float sqSum = simd_sum(sq);
        if (lane == 0) sgSq[sg] = sqSum;
        threadgroup_barrier(mem_flags::mem_threadgroup);
        float var = (sgSq[0] + sgSq[1] + sgSq[2] + sgSq[3] + sgSq[4] + sgSq[5] + sgSq[6] + sgSq[7]) * (1.0f / 1280.0f);
        float invStd = rsqrt(var + LN_EPS);

        device half* oRow = out + uint64_t(t) * 1280ull;
        for (uint k = 0; k < 5u; ++k) {
            uint d = tid + k * 256u;
            oRow[d] = half(fma(v[k] * invStd, gamma[d], beta[d]));
        }
    }

    kernel void cohere_enc_ln_inplace_f32(
        device float* x [[buffer(0)]],
        device const char* weights [[buffer(1)]],
        constant LNParams& p [[buffer(2)]],
        uint t [[threadgroup_position_in_grid]],
        uint tid [[thread_index_in_threadgroup]],
        uint sg [[simdgroup_index_in_threadgroup]],
        uint lane [[thread_index_in_simdgroup]]
    ) {
        device float* xRow = x + uint64_t(t) * 1280ull;
        device const float* fW = (device const float*)weights;
        device const float* gamma = fW + p.wOff;
        device const float* beta = fW + p.bOff;

        float v[5];
        float s = 0.0f;
        for (uint k = 0; k < 5u; ++k) {
            uint d = tid + k * 256u;
            v[k] = xRow[d];
            s += v[k];
        }

        threadgroup float sgSum[8];
        threadgroup float sgSq[8];
        float sSum = simd_sum(s);
        if (lane == 0) sgSum[sg] = sSum;
        threadgroup_barrier(mem_flags::mem_threadgroup);
        float mean = (sgSum[0] + sgSum[1] + sgSum[2] + sgSum[3] + sgSum[4] + sgSum[5] + sgSum[6] + sgSum[7]) * (1.0f / 1280.0f);

        float sq = 0.0f;
        for (uint k = 0; k < 5u; ++k) {
            v[k] -= mean;
            sq = fma(v[k], v[k], sq);
        }
        float sqSum = simd_sum(sq);
        if (lane == 0) sgSq[sg] = sqSum;
        threadgroup_barrier(mem_flags::mem_threadgroup);
        float var = (sgSq[0] + sgSq[1] + sgSq[2] + sgSq[3] + sgSq[4] + sgSq[5] + sgSq[6] + sgSq[7]) * (1.0f / 1280.0f);
        float invStd = rsqrt(var + LN_EPS);

        for (uint k = 0; k < 5u; ++k) {
            uint d = tid + k * 256u;
            xRow[d] = fma(v[k] * invStd, gamma[d], beta[d]);
        }
    }

    kernel void cohere_enc_f32_to_f16(
        device const float* src [[buffer(0)]],
        device half* dst [[buffer(1)]],
        constant uint& count [[buffer(2)]],
        uint gid [[thread_position_in_grid]]
    ) {
        if (gid < count) dst[gid] = half(src[gid]);
    }

    struct GemmParams {
        uint64_t wOff;
        uint64_t sOff;
        uint64_t bOff;
        uint M;
        uint N;
        uint K;
        uint mode; // 0=store f16, 1=silu f16, 2=store f32, 3=add f32, 4=add 0.5*val f32, 5=relu f16
    };

    // High-throughput W8A16 simdgroup_matrix GEMM: BM=32, BN=32, BK=32, 4 simdgroups (128 threads).
    // Loads exact int8 weights as exact half integers (-128..127) and applies per-channel fp32 scale
    // and bias in the fp32 epilogue for zero FP16 weight rounding loss and faster inner loops.
    kernel void cohere_enc_w8a16_gemm(
        device const half* A [[buffer(0)]],
        device const char* weights [[buffer(1)]],
        device half* outF16 [[buffer(2)]],
        device float* outF32 [[buffer(3)]],
        constant GemmParams& p [[buffer(4)]],
        uint2 tgid [[threadgroup_position_in_grid]],
        uint tid [[thread_index_in_threadgroup]],
        uint sg [[simdgroup_index_in_threadgroup]]
    ) {
        const uint m0 = tgid.y * 32u;
        const uint n0 = tgid.x * 32u;
        const uint sgM = (sg >> 1) * 16u;
        const uint sgN = (sg & 1u) * 16u;

        threadgroup half As[32 * 32];
        threadgroup half Bs[32 * 32];

        simdgroup_float8x8 acc00 = make_filled_simdgroup_matrix<float, 8, 8>(0.0f);
        simdgroup_float8x8 acc01 = make_filled_simdgroup_matrix<float, 8, 8>(0.0f);
        simdgroup_float8x8 acc10 = make_filled_simdgroup_matrix<float, 8, 8>(0.0f);
        simdgroup_float8x8 acc11 = make_filled_simdgroup_matrix<float, 8, 8>(0.0f);

        const uint loadRow = tid >> 2;         // 0..31
        const uint loadCol = (tid & 3u) * 8u;  // 0, 8, 16, 24

        const uint gmA = m0 + loadRow;
        const uint gnW = n0 + loadRow;
        device const float* fW = (device const float*)weights;
        device const char* wBase = weights + p.wOff;

        for (uint k0 = 0; k0 < p.K; k0 += 32u) {
            if (gmA < p.M) {
                device const half4* aPtr = (device const half4*)(A + uint64_t(gmA) * uint64_t(p.K) + k0 + loadCol);
                *(threadgroup half4*)(As + loadRow * 32u + loadCol) = aPtr[0];
                *(threadgroup half4*)(As + loadRow * 32u + loadCol + 4u) = aPtr[1];
            } else {
                *(threadgroup half4*)(As + loadRow * 32u + loadCol) = half4(0);
                *(threadgroup half4*)(As + loadRow * 32u + loadCol + 4u) = half4(0);
            }

            if (gnW < p.N) {
                device const char4* wPtr = (device const char4*)(wBase + uint64_t(gnW) * uint64_t(p.K) + k0 + loadCol);
                half4 d0 = half4(wPtr[0]);
                half4 d1 = half4(wPtr[1]);
                Bs[(loadCol + 0u) * 32u + loadRow] = d0.x;
                Bs[(loadCol + 1u) * 32u + loadRow] = d0.y;
                Bs[(loadCol + 2u) * 32u + loadRow] = d0.z;
                Bs[(loadCol + 3u) * 32u + loadRow] = d0.w;
                Bs[(loadCol + 4u) * 32u + loadRow] = d1.x;
                Bs[(loadCol + 5u) * 32u + loadRow] = d1.y;
                Bs[(loadCol + 6u) * 32u + loadRow] = d1.z;
                Bs[(loadCol + 7u) * 32u + loadRow] = d1.w;
            } else {
                for (uint i = 0; i < 8u; ++i) Bs[(loadCol + i) * 32u + loadRow] = half(0);
            }

            threadgroup_barrier(mem_flags::mem_threadgroup);

            for (uint kk = 0; kk < 32u; kk += 8u) {
                simdgroup_half8x8 a0, a1, b0, b1;
                simdgroup_load(a0, As + (sgM + 0u) * 32u + kk, 32u);
                simdgroup_load(a1, As + (sgM + 8u) * 32u + kk, 32u);
                simdgroup_load(b0, Bs + kk * 32u + (sgN + 0u), 32u);
                simdgroup_load(b1, Bs + kk * 32u + (sgN + 8u), 32u);
                simdgroup_multiply_accumulate(acc00, a0, b0, acc00);
                simdgroup_multiply_accumulate(acc01, a0, b1, acc01);
                simdgroup_multiply_accumulate(acc10, a1, b0, acc10);
                simdgroup_multiply_accumulate(acc11, a1, b1, acc11);
            }

            threadgroup_barrier(mem_flags::mem_threadgroup);
        }

        threadgroup float Cs[32 * 32];
        simdgroup_store(acc00, Cs + (sgM + 0u) * 32u + (sgN + 0u), 32u);
        simdgroup_store(acc01, Cs + (sgM + 0u) * 32u + (sgN + 8u), 32u);
        simdgroup_store(acc10, Cs + (sgM + 8u) * 32u + (sgN + 0u), 32u);
        simdgroup_store(acc11, Cs + (sgM + 8u) * 32u + (sgN + 8u), 32u);
        threadgroup_barrier(mem_flags::mem_threadgroup);

        if (gmA < p.M) {
            device const float* scale = fW + p.sOff;
            device const float* bias = fW + p.bOff;
            uint64_t outRow = uint64_t(gmA) * uint64_t(p.N);
            for (uint i = 0; i < 8u; ++i) {
                uint col = loadCol + i;
                uint gn = n0 + col;
                if (gn < p.N) {
                    float val = fma(Cs[loadRow * 32u + col], scale[gn], bias[gn]);
                    if (p.mode == 0u) {
                        outF16[outRow + gn] = half(val);
                    } else if (p.mode == 1u) {
                        outF16[outRow + gn] = half(val / (1.0f + exp(-val)));
                    } else if (p.mode == 2u) {
                        outF32[outRow + gn] = val;
                    } else if (p.mode == 3u) {
                        outF32[outRow + gn] += val;
                    } else if (p.mode == 4u) {
                        outF32[outRow + gn] += 0.5f * val;
                    } else {
                        outF16[outRow + gn] = half(max(0.0f, val));
                    }
                }
            }
        }
    }

    struct AttnParams {
        uint64_t posUOff;
        uint64_t posVOff;
        uint64_t posKWOff;
        uint64_t posKSOff;
        uint T;
        uint pad;
    };

    // RelPos Multi-Head Self-Attention. Grid = (T, 8), TG = (160, 1, 1) (5 simdgroups).
    // Coalesced AC via simd_sum across headDim=160 (5 elements per lane) + coalesced BD along posIdx.
    kernel void cohere_enc_relpos_attn(
        device const half* Q [[buffer(0)]],
        device const half* K [[buffer(1)]],
        device const half* V [[buffer(2)]],
        device const char* weights [[buffer(3)]],
        device half* out [[buffer(4)]],
        constant AttnParams& p [[buffer(5)]],
        uint2 tgid [[threadgroup_position_in_grid]],
        uint tid [[thread_index_in_threadgroup]],
        uint sg [[simdgroup_index_in_threadgroup]],
        uint lane [[thread_index_in_simdgroup]]
    ) {
        const uint t = tgid.x;
        const uint h = tgid.y;
        const uint headOff = h * 160u;

        threadgroup float qU[160];
        threadgroup float qV[160];
        threadgroup float scores[512];
        threadgroup float sgMax[5];
        threadgroup float sgSum[5];

        device const float* fW = (device const float*)weights;
        float qVal = float(Q[uint64_t(t) * 1280ull + headOff + tid]);
        qU[tid] = qVal + fW[p.posUOff + headOff + tid];
        qV[tid] = qVal + fW[p.posVOff + headOff + tid];
        threadgroup_barrier(mem_flags::mem_threadgroup);

        const uint T = p.T;

        // 1a. Content scores AC: 5 simdgroups stride over s; 32 lanes coalesce 5 dims each across K[s, headOff..+160].
        float qu0 = qU[lane];
        float qu1 = qU[lane + 32u];
        float qu2 = qU[lane + 64u];
        float qu3 = qU[lane + 96u];
        float qu4 = qU[lane + 128u];
        for (uint s = sg; s < T; s += 5u) {
            device const half* kRow = K + uint64_t(s) * 1280ull + headOff;
            float dotPart = fma(qu0, float(kRow[lane]),
                            fma(qu1, float(kRow[lane + 32u]),
                            fma(qu2, float(kRow[lane + 64u]),
                            fma(qu3, float(kRow[lane + 96u]),
                                qu4 * float(kRow[lane + 128u])))));
            float ac = simd_sum(dotPart);
            if (lane == 0) scores[s] = ac;
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);

        // 1b. Relative position scores BD: coalesced along posK's contiguous 875-pos dimension!
        device const char* posKHead = weights + p.posKWOff + uint64_t(h) * (160ull * 875ull);
        device const float* posKScale = fW + p.posKSOff;
        for (uint s = tid; s < T; s += 160u) {
            uint posIdx = 437u + s - t;
            float bd = 0.0f;
            for (uint d = 0; d < 160u; ++d) {
                bd = fma(qV[d], float(posKHead[uint64_t(d) * 875ull + posIdx]), bd);
            }
            scores[s] = (scores[s] + bd * posKScale[posIdx]) * ATTN_SCALE;
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);

        // Softmax over scores[0..<T] across 160 threads (5 simdgroups)
        float localMax = -INFINITY;
        for (uint s = tid; s < T; s += 160u) {
            localMax = max(localMax, scores[s]);
        }
        float sgM = simd_max(localMax);
        if (lane == 0) sgMax[sg] = sgM;
        threadgroup_barrier(mem_flags::mem_threadgroup);
        float maxVal = max(max(max(sgMax[0], sgMax[1]), max(sgMax[2], sgMax[3])), sgMax[4]);

        float localSum = 0.0f;
        for (uint s = tid; s < T; s += 160u) {
            float e = exp(scores[s] - maxVal);
            scores[s] = e;
            localSum += e;
        }
        float sgS = simd_sum(localSum);
        if (lane == 0) sgSum[sg] = sgS;
        threadgroup_barrier(mem_flags::mem_threadgroup);
        float invSum = 1.0f / (sgSum[0] + sgSum[1] + sgSum[2] + sgSum[3] + sgSum[4]);

        for (uint s = tid; s < T; s += 160u) {
            scores[s] *= invSum;
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);

        // Weighted sum of V: thread tid in 0..159 owns head dim tid (100% coalesced across V[s, headOff + tid])
        float acc = 0.0f;
        for (uint s = 0; s < T; ++s) {
            acc = fma(scores[s], float(V[uint64_t(s) * 1280ull + headOff + tid]), acc);
        }
        out[uint64_t(t) * 1280ull + headOff + tid] = half(acc);
    }

    // GLU: pw1 [T, 2560] -> glu [T, 1280]
    kernel void cohere_enc_glu(
        device const half* pw1 [[buffer(0)]],
        device half* glu [[buffer(1)]],
        constant uint& T [[buffer(2)]],
        uint gid [[thread_position_in_grid]]
    ) {
        uint total = T * 1280u;
        if (gid >= total) return;
        uint t = gid / 1280u;
        uint c = gid % 1280u;
        uint64_t base = uint64_t(t) * 2560ull;
        float a = float(pw1[base + c]);
        float b = float(pw1[base + 1280u + c]);
        glu[gid] = half(a / (1.0f + exp(-b)));
    }

    struct DWConv9Params {
        uint64_t wOff;
        uint64_t sOff;
        uint64_t bOff;
        uint T;
        uint pad;
    };

    // Depthwise 1D conv (kernel=9, pad=4, groups=1280) + SiLU on [T, 1280]
    kernel void cohere_enc_dwconv9_silu(
        device const half* glu [[buffer(0)]],
        device const char* weights [[buffer(1)]],
        device half* out [[buffer(2)]],
        constant DWConv9Params& p [[buffer(3)]],
        uint gid [[thread_position_in_grid]]
    ) {
        uint total = p.T * 1280u;
        if (gid >= total) return;
        uint t = gid / 1280u;
        uint c = gid % 1280u;

        device const char* w = weights + p.wOff + uint64_t(c) * 9ull;
        device const float* fW = (device const float*)weights;
        float sc = fW[p.sOff + c];
        float acc = 0.0f;
        int tBase = int(t) - 4;
        for (int k = 0; k < 9; ++k) {
            int ti = tBase + k;
            if (ti < 0 || ti >= int(p.T)) continue;
            acc = fma(float(glu[uint64_t(ti) * 1280ull + c]), float(w[k]), acc);
        }
        float v = acc * sc + fW[p.bOff + c];
        out[gid] = half(v / (1.0f + exp(-v)));
    }
    """
}
