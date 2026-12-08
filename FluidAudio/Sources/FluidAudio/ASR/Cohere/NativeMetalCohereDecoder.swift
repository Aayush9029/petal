@preconcurrency import CoreML
import Darwin
import Foundation
import Metal
import MetalPerformanceShaders

/// Native Metal FP16 decoder for Cohere Transcribe (`cohere_decoder_cache_external_v3.mlmodelc`).
///
/// Key optimizations over CoreML `cohere_decoder_cache_external_v3.mlmodelc`:
/// 1. Zero-copy `mmap` of `weights/weight.bin` directly into a shared `MTLBuffer` — eliminates
///    CoreML model compilation/load overhead (~1.0–1.5 s -> ~5–15 ms).
/// 2. Precomputes cross-attention K and V projections ONCE per chunk (only for `validEncFrames`
///    instead of all 438 padded frames) via `MPSMatrixMultiplication` instead of recomputing
///    14.7 GFLOPs of cross-attention K/V projections on every single decoded token.
/// 3. Keeps self-attention KV cache resident on GPU in FP16 and attends only over `0...position`
///    (instead of casting 32 MB of FP32 KV caches every step and attending over 256 padded slots).
/// 4. Executes all 8 decoder layers + final norm + tied LM head inside a single Metal command
///    encoder per step (~1–2 ms/token on Apple Silicon) and batches all prompt prefill tokens
///    into one GPU submission without computing intermediate logits.
@available(macOS 14, iOS 17, *)
public final class NativeMetalCohereDecoder: @unchecked Sendable {

    public static let numLayers = 8
    public static let numHeads = 8
    public static let headDim = 128
    public static let dModel = 1024
    public static let ffnDim = 4096
    public static let vocabSize = 16_384
    public static let maxPositions = 1024
    public static let maxSelfLen = 256
    public static let maxEncLen = 438

    struct LayerOffsets {
        let ln1W: UInt64
        let ln1B: UInt64
        let selfQW: UInt64
        let selfQB: UInt64
        let selfKW: UInt64
        let selfKB: UInt64
        let selfVW: UInt64
        let selfVB: UInt64
        let selfOutW: UInt64
        let selfOutB: UInt64
        let ln2W: UInt64
        let ln2B: UInt64
        let crossQW: UInt64
        let crossQB: UInt64
        let crossKWByteOffset: Int
        let crossKB: UInt64
        let crossVWByteOffset: Int
        let crossVB: UInt64
        let crossOutW: UInt64
        let crossOutB: UInt64
        let ln3W: UInt64
        let ln3B: UInt64
        let ffnInW: UInt64
        let ffnInB: UInt64
        let ffnOutW: UInt64
        let ffnOutB: UInt64
    }

    // Metal objects
    public let device: MTLDevice
    public let commandQueue: MTLCommandQueue
    private let weightsBuffer: MTLBuffer

    // Pipelines
    private let psoF32ToF16: MTLComputePipelineState
    private let psoAddBiasTransposeKV: MTLComputePipelineState
    private let psoEmbedAndLN: MTLComputePipelineState
    private let psoLayerNorm: MTLComputePipelineState
    private let psoSelfQKV: MTLComputePipelineState
    private let psoGemv: MTLComputePipelineState
    private let psoMHA: MTLComputePipelineState

    // Weight offsets (in half elements from start of weightsBuffer, except MPS byte offsets)
    private let tokenEmbW: UInt64
    private let posEmbW: UInt64
    private let embLnW: UInt64
    private let embLnB: UInt64
    private let layers: [LayerOffsets]
    private let finalLnW: UInt64
    private let finalLnB: UInt64
    private let lmHeadB: UInt64

    /// Per-transcription reusable GPU workspace buffers.
    public final class Workspace {
        let encHiddenF32: MTLBuffer      // [maxEncLen * dModel] Float32 (shared)
        let encHiddenF16: MTLBuffer      // [maxEncLen * dModel] Float16
        let crossKVScratch: MTLBuffer    // [maxEncLen * dModel] Float16
        let crossKCache: MTLBuffer       // [numLayers * numHeads * maxEncLen * headDim] Float16
        let crossVCache: MTLBuffer       // [numLayers * numHeads * maxEncLen * headDim] Float16
        let selfKCache: MTLBuffer        // [numLayers * numHeads * maxSelfLen * headDim] Float16
        let selfVCache: MTLBuffer        // [numLayers * numHeads * maxSelfLen * headDim] Float16
        let xBuf: MTLBuffer              // [dModel] Float32
        let normBuf: MTLBuffer           // [dModel] Float32
        let qBuf: MTLBuffer              // [dModel] Float32
        let attnOutBuf: MTLBuffer        // [dModel] Float32
        let ffnBuf: MTLBuffer            // [ffnDim] Float32
        let logitsBuf: MTLBuffer         // [vocabSize] Float32 (shared)
        let logitsPtr: UnsafeMutablePointer<Float>
        let encHiddenF32Ptr: UnsafeMutablePointer<Float>

        var validEncFrames: Int = 0
        var seenTokens: [Bool]
        var seenTokenList: [Int] = []

        init(device: MTLDevice) throws {
            let maxEncElems = NativeMetalCohereDecoder.maxEncLen * NativeMetalCohereDecoder.dModel
            let crossKVElems =
                NativeMetalCohereDecoder.numLayers
                * NativeMetalCohereDecoder.numHeads
                * NativeMetalCohereDecoder.maxEncLen
                * NativeMetalCohereDecoder.headDim
            let selfKVElems =
                NativeMetalCohereDecoder.numLayers
                * NativeMetalCohereDecoder.numHeads
                * NativeMetalCohereDecoder.maxSelfLen
                * NativeMetalCohereDecoder.headDim

            func allocShared(_ bytes: Int) throws -> MTLBuffer {
                guard let buf = device.makeBuffer(length: bytes, options: .storageModeShared) else {
                    throw CohereAsrError.decodingFailed("Failed to allocate Metal shared buffer (\(bytes) bytes)")
                }
                return buf
            }
            func allocPrivate(_ bytes: Int) throws -> MTLBuffer {
                guard let buf = device.makeBuffer(length: bytes, options: .storageModePrivate) else {
                    throw CohereAsrError.decodingFailed("Failed to allocate Metal private buffer (\(bytes) bytes)")
                }
                return buf
            }

            self.encHiddenF32 = try allocShared(maxEncElems * MemoryLayout<Float>.stride)
            self.encHiddenF16 = try allocPrivate(maxEncElems * MemoryLayout<UInt16>.stride)
            self.crossKVScratch = try allocPrivate(maxEncElems * MemoryLayout<UInt16>.stride)
            self.crossKCache = try allocPrivate(crossKVElems * MemoryLayout<UInt16>.stride)
            self.crossVCache = try allocPrivate(crossKVElems * MemoryLayout<UInt16>.stride)
            self.selfKCache = try allocPrivate(selfKVElems * MemoryLayout<UInt16>.stride)
            self.selfVCache = try allocPrivate(selfKVElems * MemoryLayout<UInt16>.stride)
            self.xBuf = try allocPrivate(NativeMetalCohereDecoder.dModel * MemoryLayout<Float>.stride)
            self.normBuf = try allocPrivate(NativeMetalCohereDecoder.dModel * MemoryLayout<Float>.stride)
            self.qBuf = try allocPrivate(NativeMetalCohereDecoder.dModel * MemoryLayout<Float>.stride)
            self.attnOutBuf = try allocPrivate(NativeMetalCohereDecoder.dModel * MemoryLayout<Float>.stride)
            self.ffnBuf = try allocPrivate(NativeMetalCohereDecoder.ffnDim * MemoryLayout<Float>.stride)
            self.logitsBuf = try allocShared(NativeMetalCohereDecoder.vocabSize * MemoryLayout<Float>.stride)

            self.logitsPtr = logitsBuf.contents().assumingMemoryBound(to: Float.self)
            self.encHiddenF32Ptr = encHiddenF32.contents().assumingMemoryBound(to: Float.self)
            self.seenTokens = [Bool](repeating: false, count: NativeMetalCohereDecoder.vocabSize)
            self.seenTokenList.reserveCapacity(NativeMetalCohereDecoder.maxSelfLen)
        }
    }

    public func makeWorkspace() throws -> Workspace {
        try Workspace(device: device)
    }

    /// Attempt to load `NativeMetalCohereDecoder` from a compiled `cohere_decoder_cache_external_v3.mlmodelc`.
    /// Returns `nil` if Metal is unavailable or the bundle does not match the expected FP16 schema.
    public static func load(
        from modelDir: URL,
        device existingDevice: MTLDevice? = nil,
        commandQueue existingQueue: MTLCommandQueue? = nil
    ) -> NativeMetalCohereDecoder? {
        guard let device = existingDevice ?? MTLCreateSystemDefaultDevice(),
            let commandQueue = existingQueue ?? device.makeCommandQueue()
        else { return nil }

        let milURL = modelDir.appendingPathComponent("model.mil")
        let weightURL = modelDir.appendingPathComponent("weights/weight.bin")
        guard let milText = try? String(contentsOf: milURL, encoding: .utf8) else { return nil }

        // Parse name -> blob header offset from model.mil.
        let blobOffsets = parseBlobOffsets(from: milText)
        guard blobOffsets.count >= 215 else { return nil }

        // Memory-map weights/weight.bin with copy-on-write (read-only usage; zero copies).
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

        // Validate and resolve FP16 data byte offsets for every required tensor.
        func resolveHalfOffset(_ name: String, expectedCount: Int) -> UInt64? {
            guard let headerOff = blobOffsets[name] else { return nil }
            guard let dataByteOff = validateFP16Blob(basePtr: basePtr, fileSize: fileSize, headerOffset: headerOff, expectedCount: expectedCount) else {
                return nil
            }
            return UInt64(dataByteOff / 2)
        }

        func resolveByteOffset(_ name: String, expectedCount: Int) -> Int? {
            guard let headerOff = blobOffsets[name] else { return nil }
            return validateFP16Blob(basePtr: basePtr, fileSize: fileSize, headerOffset: headerOff, expectedCount: expectedCount)
        }

        guard
            let tokenEmbW = resolveHalfOffset("embedding_token_embedding_weight_to_fp16", expectedCount: vocabSize * dModel),
            let posEmbW = resolveHalfOffset("embedding_position_embedding_pos_enc_to_fp16", expectedCount: maxPositions * dModel),
            let embLnW = resolveHalfOffset("embedding_layer_norm_weight_to_fp16", expectedCount: dModel),
            let embLnB = resolveHalfOffset("embedding_layer_norm_bias_to_fp16", expectedCount: dModel),
            let finalLnW = resolveHalfOffset("final_norm_weight_to_fp16", expectedCount: dModel),
            let finalLnB = resolveHalfOffset("final_norm_bias_to_fp16", expectedCount: dModel),
            let lmHeadB = resolveHalfOffset("lm_head_bias_to_fp16", expectedCount: vocabSize)
        else {
            munmap(basePtr, mappedLength)
            return nil
        }

        var layers: [LayerOffsets] = []
        layers.reserveCapacity(numLayers)
        for l in 0..<numLayers {
            let p = "layers_\(l)_"
            guard
                let ln1W = resolveHalfOffset("\(p)layer_norm_1_weight_to_fp16", expectedCount: dModel),
                let ln1B = resolveHalfOffset("\(p)layer_norm_1_bias_to_fp16", expectedCount: dModel),
                let selfQW = resolveHalfOffset("\(p)first_sub_layer_query_net_weight_to_fp16", expectedCount: dModel * dModel),
                let selfQB = resolveHalfOffset("\(p)first_sub_layer_query_net_bias_to_fp16", expectedCount: dModel),
                let selfKW = resolveHalfOffset("\(p)first_sub_layer_key_net_weight_to_fp16", expectedCount: dModel * dModel),
                let selfKB = resolveHalfOffset("\(p)first_sub_layer_key_net_bias_to_fp16", expectedCount: dModel),
                let selfVW = resolveHalfOffset("\(p)first_sub_layer_value_net_weight_to_fp16", expectedCount: dModel * dModel),
                let selfVB = resolveHalfOffset("\(p)first_sub_layer_value_net_bias_to_fp16", expectedCount: dModel),
                let selfOutW = resolveHalfOffset("\(p)first_sub_layer_out_projection_weight_to_fp16", expectedCount: dModel * dModel),
                let selfOutB = resolveHalfOffset("\(p)first_sub_layer_out_projection_bias_to_fp16", expectedCount: dModel),
                let ln2W = resolveHalfOffset("\(p)layer_norm_2_weight_to_fp16", expectedCount: dModel),
                let ln2B = resolveHalfOffset("\(p)layer_norm_2_bias_to_fp16", expectedCount: dModel),
                let crossQW = resolveHalfOffset("\(p)second_sub_layer_query_net_weight_to_fp16", expectedCount: dModel * dModel),
                let crossQB = resolveHalfOffset("\(p)second_sub_layer_query_net_bias_to_fp16", expectedCount: dModel),
                let crossKWByteOffset = resolveByteOffset("\(p)second_sub_layer_key_net_weight_to_fp16", expectedCount: dModel * dModel),
                let crossKB = resolveHalfOffset("\(p)second_sub_layer_key_net_bias_to_fp16", expectedCount: dModel),
                let crossVWByteOffset = resolveByteOffset("\(p)second_sub_layer_value_net_weight_to_fp16", expectedCount: dModel * dModel),
                let crossVB = resolveHalfOffset("\(p)second_sub_layer_value_net_bias_to_fp16", expectedCount: dModel),
                let crossOutW = resolveHalfOffset("\(p)second_sub_layer_out_projection_weight_to_fp16", expectedCount: dModel * dModel),
                let crossOutB = resolveHalfOffset("\(p)second_sub_layer_out_projection_bias_to_fp16", expectedCount: dModel),
                let ln3W = resolveHalfOffset("\(p)layer_norm_3_weight_to_fp16", expectedCount: dModel),
                let ln3B = resolveHalfOffset("\(p)layer_norm_3_bias_to_fp16", expectedCount: dModel),
                let ffnInW = resolveHalfOffset("\(p)third_sub_layer_dense_in_weight_to_fp16", expectedCount: ffnDim * dModel),
                let ffnInB = resolveHalfOffset("\(p)third_sub_layer_dense_in_bias_to_fp16", expectedCount: ffnDim),
                let ffnOutW = resolveHalfOffset("\(p)third_sub_layer_dense_out_weight_to_fp16", expectedCount: dModel * ffnDim),
                let ffnOutB = resolveHalfOffset("\(p)third_sub_layer_dense_out_bias_to_fp16", expectedCount: dModel)
            else {
                munmap(basePtr, mappedLength)
                return nil
            }
            layers.append(
                LayerOffsets(
                    ln1W: ln1W, ln1B: ln1B,
                    selfQW: selfQW, selfQB: selfQB,
                    selfKW: selfKW, selfKB: selfKB,
                    selfVW: selfVW, selfVB: selfVB,
                    selfOutW: selfOutW, selfOutB: selfOutB,
                    ln2W: ln2W, ln2B: ln2B,
                    crossQW: crossQW, crossQB: crossQB,
                    crossKWByteOffset: crossKWByteOffset, crossKB: crossKB,
                    crossVWByteOffset: crossVWByteOffset, crossVB: crossVB,
                    crossOutW: crossOutW, crossOutB: crossOutB,
                    ln3W: ln3W, ln3B: ln3B,
                    ffnInW: ffnInW, ffnInB: ffnInB,
                    ffnOutW: ffnOutW, ffnOutB: ffnOutB
                )
            )
        }

        // Create zero-copy MTLBuffer backed by the mmap'd weights file.
        let weightsBuffer: MTLBuffer
        if let noCopy = device.makeBuffer(
            bytesNoCopy: basePtr,
            length: mappedLength,
            options: .storageModeShared,
            deallocator: { ptr, len in munmap(ptr, len) }
        ) {
            weightsBuffer = noCopy
        } else {
            defer { munmap(basePtr, mappedLength) }
            guard let copied = device.makeBuffer(bytes: basePtr, length: fileSize, options: .storageModeShared) else {
                return nil
            }
            weightsBuffer = copied
        }

        // Compile MSL compute kernels.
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
            let psoF32ToF16 = makePSO("cohere_f32_to_f16"),
            let psoAddBiasTransposeKV = makePSO("cohere_add_bias_transpose_kv"),
            let psoEmbedAndLN = makePSO("cohere_embed_and_ln"),
            let psoLayerNorm = makePSO("cohere_layer_norm_1024"),
            let psoSelfQKV = makePSO("cohere_self_qkv_gemv"),
            let psoGemv = makePSO("cohere_gemv_fp16"),
            let psoMHA = makePSO("cohere_mha_decode")
        else { return nil }

        return NativeMetalCohereDecoder(
            device: device,
            commandQueue: commandQueue,
            weightsBuffer: weightsBuffer,
            psoF32ToF16: psoF32ToF16,
            psoAddBiasTransposeKV: psoAddBiasTransposeKV,
            psoEmbedAndLN: psoEmbedAndLN,
            psoLayerNorm: psoLayerNorm,
            psoSelfQKV: psoSelfQKV,
            psoGemv: psoGemv,
            psoMHA: psoMHA,
            tokenEmbW: tokenEmbW,
            posEmbW: posEmbW,
            embLnW: embLnW,
            embLnB: embLnB,
            layers: layers,
            finalLnW: finalLnW,
            finalLnB: finalLnB,
            lmHeadB: lmHeadB
        )
    }

    private init(
        device: MTLDevice,
        commandQueue: MTLCommandQueue,
        weightsBuffer: MTLBuffer,
        psoF32ToF16: MTLComputePipelineState,
        psoAddBiasTransposeKV: MTLComputePipelineState,
        psoEmbedAndLN: MTLComputePipelineState,
        psoLayerNorm: MTLComputePipelineState,
        psoSelfQKV: MTLComputePipelineState,
        psoGemv: MTLComputePipelineState,
        psoMHA: MTLComputePipelineState,
        tokenEmbW: UInt64,
        posEmbW: UInt64,
        embLnW: UInt64,
        embLnB: UInt64,
        layers: [LayerOffsets],
        finalLnW: UInt64,
        finalLnB: UInt64,
        lmHeadB: UInt64
    ) {
        self.device = device
        self.commandQueue = commandQueue
        self.weightsBuffer = weightsBuffer
        self.psoF32ToF16 = psoF32ToF16
        self.psoAddBiasTransposeKV = psoAddBiasTransposeKV
        self.psoEmbedAndLN = psoEmbedAndLN
        self.psoLayerNorm = psoLayerNorm
        self.psoSelfQKV = psoSelfQKV
        self.psoGemv = psoGemv
        self.psoMHA = psoMHA
        self.tokenEmbW = tokenEmbW
        self.posEmbW = posEmbW
        self.embLnW = embLnW
        self.embLnB = embLnB
        self.layers = layers
        self.finalLnW = finalLnW
        self.finalLnB = finalLnB
        self.lmHeadB = lmHeadB
    }

    // MARK: - Cross-Attention K/V Precomputation (once per chunk)

    /// Copy `encoderHidden[0, 0..<validEncFrames, 0..<1024]` and precompute cross-attention
    /// K and V caches across all 8 layers on GPU.
    public func prepareChunk(
        encoderHidden: MLMultiArray,
        validEncFrames: Int,
        workspace: Workspace
    ) throws {
        let clampedFrames = max(1, min(validEncFrames, Self.maxEncLen))
        workspace.validEncFrames = clampedFrames
        let totalElems = clampedFrames * Self.dModel

        // Copy only valid frames from encoderHidden into shared GPU staging buffer.
        if encoderHidden.dataType == .float32 {
            let src = encoderHidden.dataPointer.assumingMemoryBound(to: Float.self)
            let rowStride = encoderHidden.strides[1].intValue
            let colStride = encoderHidden.strides[2].intValue
            if rowStride == Self.dModel && colStride == 1 {
                workspace.encHiddenF32Ptr.update(from: src, count: totalElems)
            } else {
                for t in 0..<clampedFrames {
                    let sRow = src + t * rowStride
                    let dRow = workspace.encHiddenF32Ptr + t * Self.dModel
                    if colStride == 1 {
                        dRow.update(from: sRow, count: Self.dModel)
                    } else {
                        for d in 0..<Self.dModel { dRow[d] = sRow[d * colStride] }
                    }
                }
            }
        } else {
            let src = encoderHidden.dataPointer.assumingMemoryBound(to: UInt16.self)
            let rowStride = encoderHidden.strides[1].intValue
            let colStride = encoderHidden.strides[2].intValue
            for t in 0..<clampedFrames {
                let sRow = src + t * rowStride
                let dRow = workspace.encHiddenF32Ptr + t * Self.dModel
                if colStride == 1 {
                    Float16Conversion.toFloat32(src: sRow, dst: dRow, count: Self.dModel)
                } else {
                    for d in 0..<Self.dModel {
                        Float16Conversion.toFloat32(src: sRow + d * colStride, dst: dRow + d, count: 1)
                    }
                }
            }
        }

        guard let cmdBuf = commandQueue.makeCommandBuffer() else {
            throw CohereAsrError.decodingFailed("Failed to create Metal command buffer for cross-KV precompute")
        }

        // 1. Convert encHiddenF32 -> encHiddenF16 on GPU.
        guard let enc0 = cmdBuf.makeComputeCommandEncoder() else {
            throw CohereAsrError.decodingFailed("Failed to create Metal compute encoder")
        }
        enc0.setComputePipelineState(psoF32ToF16)
        enc0.setBuffer(workspace.encHiddenF32, offset: 0, index: 0)
        enc0.setBuffer(workspace.encHiddenF16, offset: 0, index: 1)
        var countU32 = UInt32(totalElems)
        enc0.setBytes(&countU32, length: MemoryLayout<UInt32>.stride, index: 2)
        let tg0 = MTLSize(width: 256, height: 1, depth: 1)
        let grid0 = MTLSize(width: (totalElems + 255) / 256, height: 1, depth: 1)
        enc0.dispatchThreadgroups(grid0, threadsPerThreadgroup: tg0)
        enc0.endEncoding()

        // 2. For each layer, project K and V via MPSMatrixMultiplication and transpose to [numLayers, 8, maxEncLen, 128].
        try encodeCrossKV(
            encHiddenF16: workspace.encHiddenF16,
            clampedFrames: clampedFrames,
            cmdBuf: cmdBuf,
            workspace: workspace
        )

        // Commit asynchronously — subsequent prompt/token submissions on the same queue serialize automatically.
        cmdBuf.commit()
    }

    /// Zero-copy GPU-to-GPU path: consume `[validEncFrames, 1024]` Float16 hidden states directly
    /// from `NativeMetalCohereEncoder` on the same `MTLCommandQueue` without a CPU round-trip.
    public func prepareChunk(
        encoderHiddenF16: MTLBuffer,
        validEncFrames: Int,
        workspace: Workspace
    ) throws {
        let clampedFrames = max(1, min(validEncFrames, Self.maxEncLen))
        workspace.validEncFrames = clampedFrames
        guard let cmdBuf = commandQueue.makeCommandBuffer() else {
            throw CohereAsrError.decodingFailed("Failed to create Metal command buffer for cross-KV precompute")
        }
        try encodeCrossKV(
            encHiddenF16: encoderHiddenF16,
            clampedFrames: clampedFrames,
            cmdBuf: cmdBuf,
            workspace: workspace
        )
        cmdBuf.commit()
    }

    private func encodeCrossKV(
        encHiddenF16: MTLBuffer,
        clampedFrames: Int,
        cmdBuf: MTLCommandBuffer,
        workspace: Workspace
    ) throws {
        let totalElems = clampedFrames * Self.dModel
        let tg0 = MTLSize(width: 256, height: 1, depth: 1)
        let encDesc = MPSMatrixDescriptor(
            rows: clampedFrames, columns: Self.dModel, rowBytes: Self.dModel * 2, dataType: .float16
        )
        let weightDesc = MPSMatrixDescriptor(
            rows: Self.dModel, columns: Self.dModel, rowBytes: Self.dModel * 2, dataType: .float16
        )
        let outDesc = MPSMatrixDescriptor(
            rows: clampedFrames, columns: Self.dModel, rowBytes: Self.dModel * 2, dataType: .float16
        )
        let matA = MPSMatrix(buffer: encHiddenF16, descriptor: encDesc)
        let matC = MPSMatrix(buffer: workspace.crossKVScratch, descriptor: outDesc)
        let matmul = MPSMatrixMultiplication(
            device: device,
            transposeLeft: false,
            transposeRight: true,
            resultRows: clampedFrames,
            resultColumns: Self.dModel,
            interiorColumns: Self.dModel,
            alpha: 1.0,
            beta: 0.0
        )

        let layerStrideElems = UInt32(Self.numHeads * Self.maxEncLen * Self.headDim)
        let kvGrid = MTLSize(width: (totalElems + 255) / 256, height: 1, depth: 1)

        struct TransposeKVParams {
            var biasOffset: UInt64
            var dstLayerOffset: UInt32
            var validFrames: UInt32
            var maxFrames: UInt32
            var totalElems: UInt32
        }

        for l in 0..<Self.numLayers {
            let layer = layers[l]
            let dstLayerOff = UInt32(l) * layerStrideElems

            // Cross K
            let matWK = MPSMatrix(buffer: weightsBuffer, offset: layer.crossKWByteOffset, descriptor: weightDesc)
            matmul.encode(commandBuffer: cmdBuf, leftMatrix: matA, rightMatrix: matWK, resultMatrix: matC)

            guard let encK = cmdBuf.makeComputeCommandEncoder() else {
                throw CohereAsrError.decodingFailed("Failed to create compute encoder for cross K")
            }
            encK.setComputePipelineState(psoAddBiasTransposeKV)
            encK.setBuffer(workspace.crossKVScratch, offset: 0, index: 0)
            encK.setBuffer(weightsBuffer, offset: 0, index: 1)
            encK.setBuffer(workspace.crossKCache, offset: 0, index: 2)
            var paramsK = TransposeKVParams(
                biasOffset: layer.crossKB,
                dstLayerOffset: dstLayerOff,
                validFrames: UInt32(clampedFrames),
                maxFrames: UInt32(Self.maxEncLen),
                totalElems: UInt32(totalElems)
            )
            encK.setBytes(&paramsK, length: MemoryLayout<TransposeKVParams>.stride, index: 3)
            encK.dispatchThreadgroups(kvGrid, threadsPerThreadgroup: tg0)
            encK.endEncoding()

            // Cross V
            let matWV = MPSMatrix(buffer: weightsBuffer, offset: layer.crossVWByteOffset, descriptor: weightDesc)
            matmul.encode(commandBuffer: cmdBuf, leftMatrix: matA, rightMatrix: matWV, resultMatrix: matC)

            guard let encV = cmdBuf.makeComputeCommandEncoder() else {
                throw CohereAsrError.decodingFailed("Failed to create compute encoder for cross V")
            }
            encV.setComputePipelineState(psoAddBiasTransposeKV)
            encV.setBuffer(workspace.crossKVScratch, offset: 0, index: 0)
            encV.setBuffer(weightsBuffer, offset: 0, index: 1)
            encV.setBuffer(workspace.crossVCache, offset: 0, index: 2)
            var paramsV = TransposeKVParams(
                biasOffset: layer.crossVB,
                dstLayerOffset: dstLayerOff,
                validFrames: UInt32(clampedFrames),
                maxFrames: UInt32(Self.maxEncLen),
                totalElems: UInt32(totalElems)
            )
            encV.setBytes(&paramsV, length: MemoryLayout<TransposeKVParams>.stride, index: 3)
            encV.dispatchThreadgroups(kvGrid, threadsPerThreadgroup: tg0)
            encV.endEncoding()
        }
    }

    // MARK: - Prompt Prefill & Autoregressive Step

    /// Encode all prompt tokens in a single GPU submission; computes logits only for the final prompt token.
    public func prefillPrompt(_ prompt: [Int], workspace: Workspace) throws -> UnsafePointer<Float> {
        guard !prompt.isEmpty else {
            throw CohereAsrError.invalidInput("Prompt must not be empty")
        }
        guard let cmdBuf = commandQueue.makeCommandBuffer(),
            let enc = cmdBuf.makeComputeCommandEncoder()
        else {
            throw CohereAsrError.decodingFailed("Failed to create Metal command buffer for prompt prefill")
        }

        let lastIdx = prompt.count - 1
        for step in 0..<prompt.count {
            encodeSingleToken(
                enc: enc,
                tokenId: prompt[step],
                position: step,
                validEncFrames: workspace.validEncFrames,
                computeLogits: step == lastIdx,
                workspace: workspace
            )
        }
        enc.endEncoding()
        cmdBuf.commit()
        cmdBuf.waitUntilCompleted()
        if let err = cmdBuf.error {
            throw CohereAsrError.decodingFailed("Metal prompt prefill failed: \(err.localizedDescription)")
        }
        return UnsafePointer(workspace.logitsPtr)
    }

    /// Execute one autoregressive decode step on GPU and return a pointer to `vocabSize` Float32 logits.
    public func decodeStep(tokenId: Int, position: Int, workspace: Workspace) throws -> UnsafePointer<Float> {
        guard let cmdBuf = commandQueue.makeCommandBuffer(),
            let enc = cmdBuf.makeComputeCommandEncoder()
        else {
            throw CohereAsrError.decodingFailed("Failed to create Metal command buffer for decode step")
        }
        encodeSingleToken(
            enc: enc,
            tokenId: tokenId,
            position: position,
            validEncFrames: workspace.validEncFrames,
            computeLogits: true,
            workspace: workspace
        )
        enc.endEncoding()
        cmdBuf.commit()
        cmdBuf.waitUntilCompleted()
        if let err = cmdBuf.error {
            throw CohereAsrError.decodingFailed("Metal decode step failed: \(err.localizedDescription)")
        }
        return UnsafePointer(workspace.logitsPtr)
    }

    private func encodeSingleToken(
        enc: MTLComputeCommandEncoder,
        tokenId: Int,
        position: Int,
        validEncFrames: Int,
        computeLogits: Bool,
        workspace: Workspace
    ) {
        struct EmbedParams {
            var tokenEmbOff: UInt64
            var posEmbOff: UInt64
            var lnWOff: UInt64
            var lnBOff: UInt64
            var tokenId: UInt32
            var position: UInt32
        }
        struct LNParams {
            var wOff: UInt64
            var bOff: UInt64
        }
        struct SelfQKVParams {
            var qW: UInt64
            var qB: UInt64
            var kW: UInt64
            var kB: UInt64
            var vW: UInt64
            var vB: UInt64
            var layerKBase: UInt32
            var position: UInt32
            var maxSelfLen: UInt32
            var pad: UInt32
        }
        struct GemvParams {
            var wOff: UInt64
            var bOff: UInt64
            var N: UInt32
            var K: UInt32
            var mode: UInt32  // 0 = store, 1 = residual add, 2 = relu
            var pad: UInt32
        }
        struct MHAParams {
            var layerBase: UInt32
            var maxLen: UInt32
            var activeLen: UInt32
            var pad: UInt32
        }

        let tg256 = MTLSize(width: 256, height: 1, depth: 1)
        let tg128 = MTLSize(width: 128, height: 1, depth: 1)
        let grid1 = MTLSize(width: 1, height: 1, depth: 1)
        let grid8 = MTLSize(width: Self.numHeads, height: 1, depth: 1)
        let grid1024 = MTLSize(width: Self.dModel / 8, height: 1, depth: 1)        // 8 rows/TG
        let grid3072 = MTLSize(width: (Self.dModel * 3) / 8, height: 1, depth: 1)  // 8 rows/TG
        let grid4096 = MTLSize(width: Self.ffnDim / 8, height: 1, depth: 1)        // 8 rows/TG
        let gridVocab = MTLSize(width: Self.vocabSize / 8, height: 1, depth: 1)    // 8 rows/TG

        let clampedToken = UInt32(max(0, min(tokenId, Self.vocabSize - 1)))
        let clampedPos = UInt32(max(0, min(position, Self.maxSelfLen - 1)))
        let selfLayerStride = UInt32(Self.numHeads * Self.maxSelfLen * Self.headDim)
        let crossLayerStride = UInt32(Self.numHeads * Self.maxEncLen * Self.headDim)

        // 0. Embedding + Positional Embedding + Embedding LayerNorm -> xBuf
        enc.setComputePipelineState(psoEmbedAndLN)
        enc.setBuffer(weightsBuffer, offset: 0, index: 0)
        enc.setBuffer(workspace.xBuf, offset: 0, index: 1)
        var embP = EmbedParams(
            tokenEmbOff: tokenEmbW, posEmbOff: posEmbW,
            lnWOff: embLnW, lnBOff: embLnB,
            tokenId: clampedToken, position: clampedPos
        )
        enc.setBytes(&embP, length: MemoryLayout<EmbedParams>.stride, index: 2)
        enc.dispatchThreadgroups(grid1, threadsPerThreadgroup: tg256)

        // 1. 8 Transformer decoder layers
        for l in 0..<Self.numLayers {
            let layer = layers[l]
            let selfBase = UInt32(l) * selfLayerStride
            let crossBase = UInt32(l) * crossLayerStride

            // 1a. LayerNorm 1: x -> normBuf
            enc.setComputePipelineState(psoLayerNorm)
            enc.setBuffer(workspace.xBuf, offset: 0, index: 0)
            enc.setBuffer(weightsBuffer, offset: 0, index: 1)
            enc.setBuffer(workspace.normBuf, offset: 0, index: 2)
            var ln1P = LNParams(wOff: layer.ln1W, bOff: layer.ln1B)
            enc.setBytes(&ln1P, length: MemoryLayout<LNParams>.stride, index: 3)
            enc.dispatchThreadgroups(grid1, threadsPerThreadgroup: tg256)

            // 1b. Fused Self-Attention Q, K, V GEMV + direct KV cache write
            enc.setComputePipelineState(psoSelfQKV)
            enc.setBuffer(workspace.normBuf, offset: 0, index: 0)
            enc.setBuffer(weightsBuffer, offset: 0, index: 1)
            enc.setBuffer(workspace.qBuf, offset: 0, index: 2)
            enc.setBuffer(workspace.selfKCache, offset: 0, index: 3)
            enc.setBuffer(workspace.selfVCache, offset: 0, index: 4)
            var qkvP = SelfQKVParams(
                qW: layer.selfQW, qB: layer.selfQB,
                kW: layer.selfKW, kB: layer.selfKB,
                vW: layer.selfVW, vB: layer.selfVB,
                layerKBase: selfBase, position: clampedPos,
                maxSelfLen: UInt32(Self.maxSelfLen), pad: 0
            )
            enc.setBytes(&qkvP, length: MemoryLayout<SelfQKVParams>.stride, index: 5)
            enc.dispatchThreadgroups(grid3072, threadsPerThreadgroup: tg128)

            // 1c. Self-Attention MHA over 0...position -> attnOutBuf
            enc.setComputePipelineState(psoMHA)
            enc.setBuffer(workspace.qBuf, offset: 0, index: 0)
            enc.setBuffer(workspace.selfKCache, offset: 0, index: 1)
            enc.setBuffer(workspace.selfVCache, offset: 0, index: 2)
            enc.setBuffer(workspace.attnOutBuf, offset: 0, index: 3)
            var selfAttnP = MHAParams(
                layerBase: selfBase, maxLen: UInt32(Self.maxSelfLen),
                activeLen: clampedPos + 1, pad: 0
            )
            enc.setBytes(&selfAttnP, length: MemoryLayout<MHAParams>.stride, index: 4)
            enc.dispatchThreadgroups(grid8, threadsPerThreadgroup: tg128)

            // 1d. Self-Attention Out Projection + Residual: x += attnOut @ selfOutW^T + selfOutB
            enc.setComputePipelineState(psoGemv)
            enc.setBuffer(workspace.attnOutBuf, offset: 0, index: 0)
            enc.setBuffer(weightsBuffer, offset: 0, index: 1)
            enc.setBuffer(workspace.xBuf, offset: 0, index: 2)
            var selfOutP = GemvParams(
                wOff: layer.selfOutW, bOff: layer.selfOutB,
                N: UInt32(Self.dModel), K: UInt32(Self.dModel), mode: 1, pad: 0
            )
            enc.setBytes(&selfOutP, length: MemoryLayout<GemvParams>.stride, index: 3)
            enc.dispatchThreadgroups(grid1024, threadsPerThreadgroup: tg128)

            // 2a. LayerNorm 2: x -> normBuf
            enc.setComputePipelineState(psoLayerNorm)
            enc.setBuffer(workspace.xBuf, offset: 0, index: 0)
            enc.setBuffer(weightsBuffer, offset: 0, index: 1)
            enc.setBuffer(workspace.normBuf, offset: 0, index: 2)
            var ln2P = LNParams(wOff: layer.ln2W, bOff: layer.ln2B)
            enc.setBytes(&ln2P, length: MemoryLayout<LNParams>.stride, index: 3)
            enc.dispatchThreadgroups(grid1, threadsPerThreadgroup: tg256)

            // 2b. Cross-Attention Query Projection: q = normBuf @ crossQW^T + crossQB
            enc.setComputePipelineState(psoGemv)
            enc.setBuffer(workspace.normBuf, offset: 0, index: 0)
            enc.setBuffer(weightsBuffer, offset: 0, index: 1)
            enc.setBuffer(workspace.qBuf, offset: 0, index: 2)
            var crossQP = GemvParams(
                wOff: layer.crossQW, bOff: layer.crossQB,
                N: UInt32(Self.dModel), K: UInt32(Self.dModel), mode: 0, pad: 0
            )
            enc.setBytes(&crossQP, length: MemoryLayout<GemvParams>.stride, index: 3)
            enc.dispatchThreadgroups(grid1024, threadsPerThreadgroup: tg128)

            // 2c. Cross-Attention MHA over 0..<validEncFrames -> attnOutBuf
            enc.setComputePipelineState(psoMHA)
            enc.setBuffer(workspace.qBuf, offset: 0, index: 0)
            enc.setBuffer(workspace.crossKCache, offset: 0, index: 1)
            enc.setBuffer(workspace.crossVCache, offset: 0, index: 2)
            enc.setBuffer(workspace.attnOutBuf, offset: 0, index: 3)
            var crossAttnP = MHAParams(
                layerBase: crossBase, maxLen: UInt32(Self.maxEncLen),
                activeLen: UInt32(validEncFrames), pad: 0
            )
            enc.setBytes(&crossAttnP, length: MemoryLayout<MHAParams>.stride, index: 4)
            enc.dispatchThreadgroups(grid8, threadsPerThreadgroup: tg128)

            // 2d. Cross-Attention Out Projection + Residual: x += attnOut @ crossOutW^T + crossOutB
            enc.setComputePipelineState(psoGemv)
            enc.setBuffer(workspace.attnOutBuf, offset: 0, index: 0)
            enc.setBuffer(weightsBuffer, offset: 0, index: 1)
            enc.setBuffer(workspace.xBuf, offset: 0, index: 2)
            var crossOutP = GemvParams(
                wOff: layer.crossOutW, bOff: layer.crossOutB,
                N: UInt32(Self.dModel), K: UInt32(Self.dModel), mode: 1, pad: 0
            )
            enc.setBytes(&crossOutP, length: MemoryLayout<GemvParams>.stride, index: 3)
            enc.dispatchThreadgroups(grid1024, threadsPerThreadgroup: tg128)

            // 3a. LayerNorm 3: x -> normBuf
            enc.setComputePipelineState(psoLayerNorm)
            enc.setBuffer(workspace.xBuf, offset: 0, index: 0)
            enc.setBuffer(weightsBuffer, offset: 0, index: 1)
            enc.setBuffer(workspace.normBuf, offset: 0, index: 2)
            var ln3P = LNParams(wOff: layer.ln3W, bOff: layer.ln3B)
            enc.setBytes(&ln3P, length: MemoryLayout<LNParams>.stride, index: 3)
            enc.dispatchThreadgroups(grid1, threadsPerThreadgroup: tg256)

            // 3b. FFN In + ReLU: ffnBuf = relu(normBuf @ ffnInW^T + ffnInB)
            enc.setComputePipelineState(psoGemv)
            enc.setBuffer(workspace.normBuf, offset: 0, index: 0)
            enc.setBuffer(weightsBuffer, offset: 0, index: 1)
            enc.setBuffer(workspace.ffnBuf, offset: 0, index: 2)
            var ffnInP = GemvParams(
                wOff: layer.ffnInW, bOff: layer.ffnInB,
                N: UInt32(Self.ffnDim), K: UInt32(Self.dModel), mode: 2, pad: 0
            )
            enc.setBytes(&ffnInP, length: MemoryLayout<GemvParams>.stride, index: 3)
            enc.dispatchThreadgroups(grid4096, threadsPerThreadgroup: tg128)

            // 3c. FFN Out + Residual: x += ffnBuf @ ffnOutW^T + ffnOutB
            enc.setComputePipelineState(psoGemv)
            enc.setBuffer(workspace.ffnBuf, offset: 0, index: 0)
            enc.setBuffer(weightsBuffer, offset: 0, index: 1)
            enc.setBuffer(workspace.xBuf, offset: 0, index: 2)
            var ffnOutP = GemvParams(
                wOff: layer.ffnOutW, bOff: layer.ffnOutB,
                N: UInt32(Self.dModel), K: UInt32(Self.ffnDim), mode: 1, pad: 0
            )
            enc.setBytes(&ffnOutP, length: MemoryLayout<GemvParams>.stride, index: 3)
            enc.dispatchThreadgroups(grid1024, threadsPerThreadgroup: tg128)
        }

        // 2. Final LayerNorm + Tied LM Head (skipped on non-final prompt tokens)
        if computeLogits {
            enc.setComputePipelineState(psoLayerNorm)
            enc.setBuffer(workspace.xBuf, offset: 0, index: 0)
            enc.setBuffer(weightsBuffer, offset: 0, index: 1)
            enc.setBuffer(workspace.normBuf, offset: 0, index: 2)
            var finalLnP = LNParams(wOff: finalLnW, bOff: finalLnB)
            enc.setBytes(&finalLnP, length: MemoryLayout<LNParams>.stride, index: 3)
            enc.dispatchThreadgroups(grid1, threadsPerThreadgroup: tg256)

            enc.setComputePipelineState(psoGemv)
            enc.setBuffer(workspace.normBuf, offset: 0, index: 0)
            enc.setBuffer(weightsBuffer, offset: 0, index: 1)
            enc.setBuffer(workspace.logitsBuf, offset: 0, index: 2)
            var lmHeadP = GemvParams(
                wOff: tokenEmbW, bOff: lmHeadB,
                N: UInt32(Self.vocabSize), K: UInt32(Self.dModel), mode: 0, pad: 0
            )
            enc.setBytes(&lmHeadP, length: MemoryLayout<GemvParams>.stride, index: 3)
            enc.dispatchThreadgroups(gridVocab, threadsPerThreadgroup: tg128)
        }
    }

    // MARK: - MIL & Blob Parsing

    private static func parseBlobOffsets(from milText: String) -> [String: Int] {
        var result: [String: Int] = [:]
        result.reserveCapacity(224)
        for rawLine in milText.split(separator: "\n") {
            guard rawLine.contains("BLOBFILE") else { continue }
            guard let eqIdx = rawLine.firstIndex(of: "=") else { continue }
            let lhs = rawLine[..<eqIdx]
            guard let gtIdx = lhs.lastIndex(of: ">") else { continue }
            let name = lhs[lhs.index(after: gtIdx)...].trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty else { continue }
            guard let offRange = rawLine.range(of: "offset = ") else { continue }
            let tail = rawLine[offRange.upperBound...]
            guard let openParen = tail.firstIndex(of: "("),
                let closeParen = tail[tail.index(after: openParen)...].firstIndex(of: ")")
            else { continue }
            let numStr = tail[tail.index(after: openParen)..<closeParen]
            if let offset = Int(numStr) {
                result[name] = offset
            }
        }
        return result
    }

    private static func validateFP16Blob(
        basePtr: UnsafeMutableRawPointer,
        fileSize: Int,
        headerOffset: Int,
        expectedCount: Int
    ) -> Int? {
        guard headerOffset >= 0, headerOffset + 64 <= fileSize else { return nil }
        let magic = basePtr.loadUnaligned(fromByteOffset: headerOffset, as: UInt32.self)
        guard magic == 0xDEADBEEF else { return nil }
        let dtype = basePtr.loadUnaligned(fromByteOffset: headerOffset + 4, as: UInt32.self)
        guard dtype == 1 else { return nil }  // 1 = FP16
        let sizeInBytes = Int(basePtr.loadUnaligned(fromByteOffset: headerOffset + 8, as: UInt64.self))
        let dataOffset = Int(basePtr.loadUnaligned(fromByteOffset: headerOffset + 16, as: UInt64.self))
        guard sizeInBytes == expectedCount * 2,
            dataOffset >= 0,
            (dataOffset & 1) == 0,
            dataOffset + sizeInBytes <= fileSize
        else { return nil }
        return dataOffset
    }

    // MARK: - Embedded Metal Shaders

    private static let metalSource = """
    #include <metal_stdlib>
    using namespace metal;

    constant float LN_EPS = 1.0e-5f;
    constant float ATTN_SCALE = 0.08838834764831845f; // 1 / sqrt(128)

    kernel void cohere_f32_to_f16(
        device const float* src [[buffer(0)]],
        device half* dst [[buffer(1)]],
        constant uint& count [[buffer(2)]],
        uint gid [[thread_position_in_grid]]
    ) {
        if (gid < count) {
            dst[gid] = half(src[gid]);
        }
    }

    struct TransposeKVParams {
        uint64_t biasOffset;
        uint dstLayerOffset;
        uint validFrames;
        uint maxFrames;
        uint totalElems;
    };

    kernel void cohere_add_bias_transpose_kv(
        device const half* src [[buffer(0)]],
        device const half* weights [[buffer(1)]],
        device half* dst [[buffer(2)]],
        constant TransposeKVParams& p [[buffer(3)]],
        uint gid [[thread_position_in_grid]]
    ) {
        if (gid >= p.totalElems) return;
        uint t = gid >> 10;        // / 1024
        uint col = gid & 1023u;    // % 1024
        uint h = col >> 7;         // / 128
        uint d = col & 127u;       // % 128
        float v = float(src[gid]) + float(weights[p.biasOffset + col]);
        uint dstIdx = p.dstLayerOffset + (h * p.maxFrames + t) * 128u + d;
        dst[dstIdx] = half(v);
    }

    struct EmbedParams {
        uint64_t tokenEmbOff;
        uint64_t posEmbOff;
        uint64_t lnWOff;
        uint64_t lnBOff;
        uint tokenId;
        uint position;
    };

    kernel void cohere_embed_and_ln(
        device const half* weights [[buffer(0)]],
        device float* out [[buffer(1)]],
        constant EmbedParams& p [[buffer(2)]],
        uint tid [[thread_index_in_threadgroup]],
        uint sg [[simdgroup_index_in_threadgroup]],
        uint lane [[thread_index_in_simdgroup]]
    ) {
        // 256 threads handle 1024 elements (4 per thread)
        device const half4* tokRow = (device const half4*)(weights + p.tokenEmbOff + uint64_t(p.tokenId) * 1024ull);
        device const half4* posRow = (device const half4*)(weights + p.posEmbOff + uint64_t(p.position) * 1024ull);
        device const half4* lnW = (device const half4*)(weights + p.lnWOff);
        device const half4* lnB = (device const half4*)(weights + p.lnBOff);

        float4 v = float4(tokRow[tid]) + float4(posRow[tid]);

        threadgroup float sgSum[8];
        threadgroup float sgSq[8];

        float s = simd_sum(v.x + v.y + v.z + v.w);
        if (lane == 0) sgSum[sg] = s;
        threadgroup_barrier(mem_flags::mem_threadgroup);

        float mean = (sgSum[0] + sgSum[1] + sgSum[2] + sgSum[3] + sgSum[4] + sgSum[5] + sgSum[6] + sgSum[7]) * (1.0f / 1024.0f);
        float4 diff = v - mean;
        float sq = simd_sum(dot(diff, diff));
        if (lane == 0) sgSq[sg] = sq;
        threadgroup_barrier(mem_flags::mem_threadgroup);

        float var = (sgSq[0] + sgSq[1] + sgSq[2] + sgSq[3] + sgSq[4] + sgSq[5] + sgSq[6] + sgSq[7]) * (1.0f / 1024.0f);
        float invStd = rsqrt(var + LN_EPS);
        float4 res = diff * invStd * float4(lnW[tid]) + float4(lnB[tid]);
        ((device float4*)out)[tid] = res;
    }

    struct LNParams {
        uint64_t wOff;
        uint64_t bOff;
    };

    kernel void cohere_layer_norm_1024(
        device const float* x [[buffer(0)]],
        device const half* weights [[buffer(1)]],
        device float* out [[buffer(2)]],
        constant LNParams& p [[buffer(3)]],
        uint tid [[thread_index_in_threadgroup]],
        uint sg [[simdgroup_index_in_threadgroup]],
        uint lane [[thread_index_in_simdgroup]]
    ) {
        float4 v = ((device const float4*)x)[tid];
        device const half4* lnW = (device const half4*)(weights + p.wOff);
        device const half4* lnB = (device const half4*)(weights + p.bOff);

        threadgroup float sgSum[8];
        threadgroup float sgSq[8];

        float s = simd_sum(v.x + v.y + v.z + v.w);
        if (lane == 0) sgSum[sg] = s;
        threadgroup_barrier(mem_flags::mem_threadgroup);

        float mean = (sgSum[0] + sgSum[1] + sgSum[2] + sgSum[3] + sgSum[4] + sgSum[5] + sgSum[6] + sgSum[7]) * (1.0f / 1024.0f);
        float4 diff = v - mean;
        float sq = simd_sum(dot(diff, diff));
        if (lane == 0) sgSq[sg] = sq;
        threadgroup_barrier(mem_flags::mem_threadgroup);

        float var = (sgSq[0] + sgSq[1] + sgSq[2] + sgSq[3] + sgSq[4] + sgSq[5] + sgSq[6] + sgSq[7]) * (1.0f / 1024.0f);
        float invStd = rsqrt(var + LN_EPS);
        float4 res = diff * invStd * float4(lnW[tid]) + float4(lnB[tid]);
        ((device float4*)out)[tid] = res;
    }

    struct SelfQKVParams {
        uint64_t qW;
        uint64_t qB;
        uint64_t kW;
        uint64_t kB;
        uint64_t vW;
        uint64_t vB;
        uint layerKBase;
        uint position;
        uint maxSelfLen;
        uint pad;
    };

    // 4 simdgroups (128 threads) per TG, 2 rows per simdgroup = 8 rows/TG.
    // Total 3072 rows: [0..1023]=Q, [1024..2047]=K->selfKCache, [2048..3071]=V->selfVCache.
    kernel void cohere_self_qkv_gemv(
        device const float* x [[buffer(0)]],
        device const half* weights [[buffer(1)]],
        device float* qOut [[buffer(2)]],
        device half* selfKCache [[buffer(3)]],
        device half* selfVCache [[buffer(4)]],
        constant SelfQKVParams& p [[buffer(5)]],
        uint tgid [[threadgroup_position_in_grid]],
        uint sg [[simdgroup_index_in_threadgroup]],
        uint lane [[thread_index_in_simdgroup]]
    ) {
        uint globalRow = tgid * 8u + sg * 2u;
        uint kind = globalRow >> 10;       // 0=Q, 1=K, 2=V
        uint row0 = globalRow & 1023u;
        uint row1 = row0 + 1u;

        uint64_t wBase = (kind == 0u) ? p.qW : ((kind == 1u) ? p.kW : p.vW);
        uint64_t bBase = (kind == 0u) ? p.qB : ((kind == 1u) ? p.kB : p.vB);

        device const float4* x4 = (device const float4*)x;
        device const half4* w0 = (device const half4*)(weights + wBase + uint64_t(row0) * 1024ull);
        device const half4* w1 = (device const half4*)(weights + wBase + uint64_t(row1) * 1024ull);

        float4 acc0 = 0.0f;
        float4 acc1 = 0.0f;
        for (uint i = lane; i < 256u; i += 32u) {
            float4 xv = x4[i];
            acc0 = fma(float4(w0[i]), xv, acc0);
            acc1 = fma(float4(w1[i]), xv, acc1);
        }
        float s0 = simd_sum(acc0.x + acc0.y + acc0.z + acc0.w);
        float s1 = simd_sum(acc1.x + acc1.y + acc1.z + acc1.w);

        if (lane == 0) {
            float val0 = s0 + float(weights[bBase + row0]);
            float val1 = s1 + float(weights[bBase + row1]);
            if (kind == 0u) {
                qOut[row0] = val0;
                qOut[row1] = val1;
            } else {
                uint h0 = row0 >> 7;
                uint d0 = row0 & 127u;
                uint idx0 = p.layerKBase + (h0 * p.maxSelfLen + p.position) * 128u + d0;
                if (kind == 1u) {
                    selfKCache[idx0] = half(val0);
                    selfKCache[idx0 + 1u] = half(val1);
                } else {
                    selfVCache[idx0] = half(val0);
                    selfVCache[idx0 + 1u] = half(val1);
                }
            }
        }
    }

    struct GemvParams {
        uint64_t wOff;
        uint64_t bOff;
        uint N;
        uint K;
        uint mode; // 0 = store, 1 = residual add, 2 = relu
        uint pad;
    };

    // 4 simdgroups (128 threads) per TG, 2 rows per simdgroup = 8 rows/TG.
    kernel void cohere_gemv_fp16(
        device const float* x [[buffer(0)]],
        device const half* weights [[buffer(1)]],
        device float* out [[buffer(2)]],
        constant GemvParams& p [[buffer(3)]],
        uint tgid [[threadgroup_position_in_grid]],
        uint sg [[simdgroup_index_in_threadgroup]],
        uint lane [[thread_index_in_simdgroup]]
    ) {
        uint row0 = tgid * 8u + sg * 2u;
        uint row1 = row0 + 1u;
        if (row0 >= p.N) return;

        uint k4 = p.K >> 2;
        device const float4* x4 = (device const float4*)x;
        device const half4* w0 = (device const half4*)(weights + p.wOff + uint64_t(row0) * uint64_t(p.K));
        device const half4* w1 = (device const half4*)(weights + p.wOff + uint64_t(row1) * uint64_t(p.K));

        float4 acc0 = 0.0f;
        float4 acc1 = 0.0f;
        for (uint i = lane; i < k4; i += 32u) {
            float4 xv = x4[i];
            acc0 = fma(float4(w0[i]), xv, acc0);
            acc1 = fma(float4(w1[i]), xv, acc1);
        }
        float s0 = simd_sum(acc0.x + acc0.y + acc0.z + acc0.w);
        float s1 = simd_sum(acc1.x + acc1.y + acc1.z + acc1.w);

        if (lane == 0) {
            float v0 = s0 + float(weights[p.bOff + row0]);
            float v1 = s1 + float(weights[p.bOff + row1]);
            if (p.mode == 1u) {
                out[row0] += v0;
                out[row1] += v1;
            } else if (p.mode == 2u) {
                out[row0] = max(0.0f, v0);
                out[row1] = max(0.0f, v1);
            } else {
                out[row0] = v0;
                out[row1] = v1;
            }
        }
    }

    struct MHAParams {
        uint layerBase;
        uint maxLen;
        uint activeLen;
        uint pad;
    };

    // 8 threadgroups (1 per head), 128 threads (4 simdgroups) per TG.
    kernel void cohere_mha_decode(
        device const float* q [[buffer(0)]],
        device const half* kCache [[buffer(1)]],
        device const half* vCache [[buffer(2)]],
        device float* out [[buffer(3)]],
        constant MHAParams& p [[buffer(4)]],
        uint head [[threadgroup_position_in_grid]],
        uint tid [[thread_index_in_threadgroup]],
        uint sg [[simdgroup_index_in_threadgroup]],
        uint lane [[thread_index_in_simdgroup]]
    ) {
        threadgroup float scores[512];
        threadgroup float sgMax[4];
        threadgroup float sgSum[4];

        uint headOffset = head * 128u;
        device const float4* qHead4 = (device const float4*)(q + headOffset);
        float4 qv = qHead4[lane] * ATTN_SCALE;

        uint kvHeadBase = p.layerBase + head * p.maxLen * 128u;
        uint len = p.activeLen;

        // 1. Compute attention scores: 4 simdgroups stride over t in [0, len)
        for (uint t = sg; t < len; t += 4u) {
            device const half4* kRow = (device const half4*)(kCache + kvHeadBase + t * 128u);
            float4 prod = qv * float4(kRow[lane]);
            float dotVal = simd_sum(prod.x + prod.y + prod.z + prod.w);
            if (lane == 0) {
                scores[t] = dotVal;
            }
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);

        // 2. Softmax over scores[0..<len] across 128 threads
        float localMax = -INFINITY;
        for (uint t = tid; t < len; t += 128u) {
            localMax = max(localMax, scores[t]);
        }
        float sgM = simd_max(localMax);
        if (lane == 0) sgMax[sg] = sgM;
        threadgroup_barrier(mem_flags::mem_threadgroup);
        float maxVal = max(max(sgMax[0], sgMax[1]), max(sgMax[2], sgMax[3]));

        float localSum = 0.0f;
        for (uint t = tid; t < len; t += 128u) {
            float e = exp(scores[t] - maxVal);
            scores[t] = e;
            localSum += e;
        }
        float sgS = simd_sum(localSum);
        if (lane == 0) sgSum[sg] = sgS;
        threadgroup_barrier(mem_flags::mem_threadgroup);
        float invSum = 1.0f / (sgSum[0] + sgSum[1] + sgSum[2] + sgSum[3]);

        for (uint t = tid; t < len; t += 128u) {
            scores[t] *= invSum;
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);

        // 3. Weighted sum of V: each thread tid in 0..127 handles one head dimension (100% coalesced)
        float acc = 0.0f;
        device const half* vHead = vCache + kvHeadBase;
        for (uint t = 0; t < len; ++t) {
            acc = fma(scores[t], float(vHead[t * 128u + tid]), acc);
        }
        out[headOffset + tid] = acc;
    }
    """
}
