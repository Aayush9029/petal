#if arch(arm64)
import Foundation
import Metal

private struct GemmParams {
    let M: Int32
    let N: Int32
    let K: Int32
    var epilogue: Int32 = 0
}

private struct AttnInParams {
    let M: Int32
    let N: Int32
    let K: Int32
    let qdim: Int32
}

private struct Conv2dParams {
    let tin: Int32
    let fin: Int32
    let tout: Int32
    let fout: Int32
}

private struct AttnParams {
    let T: Int32
    let H: Int32
    let qd: Int32
    let pd: Int32
    let W_in: Int32
}

private struct SAApplyParams {
    let T: Int32
    let H: Int32
    let vd: Int32
}

private struct DWConvParams {
    let T: Int32
    let D: Int32
    let K: Int32
}

private struct NormParams {
    let T: Int32
    let D: Int32
    let scale: Float
    let mode: Int32
}

private struct DownParams {
    let T: Int32
    let DT: Int32
    let D: Int32
    let ds: Int32
    let D_in: Int32
}

private struct ConvertChParams {
    let T: Int32
    let D_in: Int32
    let D_out: Int32
}

private enum Epilogue: Int32 {
    // Values are shared with the Metal projection kernels.
    case store = 0, swooshL, swooshR, residual, gated, bypass, values, positions, storeF32, nonlinAB, residualCopy
}

private enum Kernel: Int, CaseIterable {
    case unpack4
    case convC0
    case convC1
    case im2ColC2
    case convNextDW
    case convNextPWFused
    case relPE
    case attnSoftQKP
    case attnQK32x32
    case attnQK64x64
    case attnRowSoft
    case saWV16
    case saWVTGK16
    case nonlinWV16
    case nlwvTGK8_32
    case nlwvTGK16_64
    case nlwvTGK16_64_8
    case zipConvDW
    case biasNorm
    case down
    case upCombine
    case convertCh
    case concatOut
    case tgkAttnIn8_32
    case tgkAttnIn16_32
    case tgk8_32_s4
    case tgk8_64_s4
    case tgk16_32_s4
    case tgk16_64_s4
    case tgk8_32_s8
    case tgk8_64_s8
    case tgk16_32_s8
    case tgk16_64_s8
    case gemm8x32_1
    case gemm16x32_2
    case gemm32x32_4
    case gemm32x64_4

    var function: String {
        switch self {
        case .unpack4: "unpack4"
        case .convC0: "conv2d_c0"
        case .convC1: "conv2d_c1"
        case .im2ColC2: "im2col_c2"
        case .convNextDW: "convnext_dw_7x7_tiled"
        case .convNextPWFused: "convnext_pw_fused"
        case .relPE: "rel_pe_kernel"
        case .attnSoftQKP: "attn_weights_softmax_qkp"
        case .attnQK32x32: "attn_qk_32x32_2"
        case .attnQK64x64: "attn_qk_64x64_4"
        case .attnRowSoft: "attn_row_softmax"
        case .saWV16: "sa_wv_mpp_16_1"
        case .saWVTGK16: "sa_wv_tgk_16_k64_s4"
        case .nonlinWV16: "nonlin_wv_16x32_2"
        case .nlwvTGK8_32: "nlwv_tgk_8x32_k32_s4"
        case .nlwvTGK16_64: "nlwv_tgk_16x32_k64_s4"
        case .nlwvTGK16_64_8: "nlwv_tgk_16x32_k64_s8"
        case .zipConvDW: "zipformer_conv_dw"
        case .biasNorm: "bias_norm_fused"
        case .down: "downsample_1d"
        case .upCombine: "upsample_combine"
        case .convertCh: "convert_channels"
        case .concatOut: "concat_out_down"
        case .tgkAttnIn8_32: "tgk_attn_in_8x32_k32_s4"
        case .tgkAttnIn16_32: "tgk_attn_in_16x32_k32_s4"
        case .tgk8_32_s4: "tgk_8x32_k32_s4"
        case .tgk8_64_s4: "tgk_8x32_k64_s4"
        case .tgk16_32_s4: "tgk_16x32_k32_s4"
        case .tgk16_64_s4: "tgk_16x32_k64_s4"
        case .tgk8_32_s8: "tgk_8x32_k32_s8"
        case .tgk8_64_s8: "tgk_8x32_k64_s8"
        case .tgk16_32_s8: "tgk_16x32_k32_s8"
        case .tgk16_64_s8: "tgk_16x32_k64_s8"
        case .gemm8x32_1: "gemm_8x32_1"
        case .gemm16x32_2: "gemm_16x32_2"
        case .gemm32x32_4: "gemm_32x32_4"
        case .gemm32x64_4: "gemm_32x64_4"
        }
    }

    static func compile(device: MTLDevice, library: MTLLibrary) async throws -> [MTLComputePipelineState] {
        try await withThrowingTaskGroup(of: (Int, MTLComputePipelineState).self) { group in
            for kernel in allCases {
                group.addTask {
                    try Task.checkCancellation()
                    guard let function = library.makeFunction(name: kernel.function) else {
                        throw TinyASRError.invalidModel("Metal kernel " + kernel.function)
                    }
                    let pipeline = try await device.makeComputePipelineState(function: function)
                    return (kernel.rawValue, pipeline)
                }
            }
            var results: [(Int, MTLComputePipelineState)] = []
            for try await result in group { results.append(result) }
            return results.sorted { $0.0 < $1.0 }.map(\.1)
        }
    }
}

private final class WeightArena {
    let buffer: MTLBuffer
    private var count = 0
    private(set) var overflow = false

    init(_ device: MTLDevice, capacity: Int) throws {
        guard let buffer = device.makeBuffer(length: capacity, options: .storageModeShared) else {
            throw TinyASRError.metalUnavailable
        }
        self.buffer = buffer
    }

    func append<T>(_ values: [T]) -> Int {
        values.withUnsafeBytes { bytes in
            let offset = (count + 63) & ~63
            count = offset + bytes.count
            guard count <= buffer.length, let base = bytes.baseAddress else {
                overflow = true
                return 0
            }
            buffer.contents().advanced(by: offset).copyMemory(from: base, byteCount: bytes.count)
            return offset
        }
    }

    func append(_ data: Data, range: Range<Int>) -> Int {
        let offset = (count + 63) & ~63
        count = offset + range.count
        guard count <= buffer.length, range.lowerBound >= 0, range.upperBound <= data.count else {
            overflow = true
            return 0
        }
        let output = UnsafeMutableRawBufferPointer(start: buffer.contents().advanced(by: offset), count: range.count)
        data.copyBytes(to: output, from: range)
        return offset
    }

    // Interleave the first 2 * halfN rows as 4-row blocks [A0..3, B0..3, ...], keeping any trailing rows intact.
    func appendInterleaved(_ data: Data, range: Range<Int>, rowBytes: Int, halfN: Int, totalN: Int) -> Int {
        let totalBytes = totalN * rowBytes
        let offset = (count + 63) & ~63
        count = offset + totalBytes
        guard count <= buffer.length,
            halfN.isMultiple(of: 4), 2 * halfN <= totalN,
            range.count == totalBytes, range.lowerBound >= 0, range.upperBound <= data.count
        else {
            overflow = true
            return 0
        }
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else {
                overflow = true
                return
            }
            let src = base.advanced(by: range.lowerBound)
            let dst = buffer.contents().advanced(by: offset)
            let blockBytes = 4 * rowBytes
            for k in 0..<(halfN / 4) {
                dst.advanced(by: (k * 8) * rowBytes).copyMemory(from: src.advanced(by: (k * 4) * rowBytes), byteCount: blockBytes)
                dst.advanced(by: (k * 8 + 4) * rowBytes).copyMemory(
                    from: src.advanced(by: (halfN + k * 4) * rowBytes), byteCount: blockBytes)
            }
            if totalN > 2 * halfN {
                let tailOff = (2 * halfN) * rowBytes
                dst.advanced(by: tailOff).copyMemory(from: src.advanced(by: tailOff), byteCount: (totalN - 2 * halfN) * rowBytes)
            }
        }
        return offset
    }
}

private struct LinearWeights {
    var scale: Int?
    let wOff: Int
    let bOff: Int
    let N: Int
    let K: Int
}

private struct ConvolutionWeights {
    let inProj: LinearWeights
    let causalW: Int
    let causalB: Int
    let chunkW: Int
    let chunkB: Int
    let scale: Int
    let combW: Int
    let combB: Int
    let outProj: LinearWeights
    let K: Int
}

private struct LayerWeights {
    let attnIn: LinearWeights
    let attnPos: LinearWeights
    let ff1In: LinearWeights, ff1Out: LinearWeights
    let ff2In: LinearWeights, ff2Out: LinearWeights
    let ff3In: LinearWeights, ff3Out: LinearWeights
    let nlIn: LinearWeights, nlOut: LinearWeights
    let sa1In: LinearWeights, sa1Out: LinearWeights
    let sa2In: LinearWeights, sa2Out: LinearWeights
    let conv1: ConvolutionWeights
    let conv2: ConvolutionWeights
    let normBias: Int
    let normScale: Float
    let bypass: Int
    let bypassMid: Int
    let heads: Int, qd: Int, pd: Int, vd: Int, hid: Int
}

private struct StackWeights {
    let layers: [LayerWeights]
    let dim: Int
    let ds: Int
    let downW: Int
    let combine: Int
}

@available(macOS 26, iOS 26, *)
final class TinyMetalEncoder: TinyASREncoding {
    private let pipelines: [MTLComputePipelineState]
    private let unpackBuffers: [MTLBuffer]
    private let queue: MTLCommandQueue
    private let arena: WeightArena
    private let scratchHeap: MTLHeap

    private let c0W: Int, c0B: Int
    private let c1W: Int, c1B: Int
    private let c2Lin: LinearWeights
    private let dwW: Int, dwB: Int
    private let pw1: LinearWeights, pw2: LinearWeights
    private let embOut: LinearWeights
    private let embNormBias: Int, embNormScale: Float
    private let langVecs: [Int]
    private let stacks: [StackWeights]
    private let outDownW: Int
    private let joinerEncProj: LinearWeights
    private let posDim: Int

    let maxFrames = 1_800
    private static let embedSliceMax = 580
    private let featsBuf: MTLBuffer
    private let c0Buf, c1Buf, col2Buf, c2Buf, dwBuf: MTLBuffer
    private let curA, curB, yStack, yStackWork: MTLBuffer
    private let outs3, outs4, outs5: MTLBuffer
    private let peBuf0, peBuf1, peBuf2, peBuf3: MTLBuffer
    private let attnQBuf, attnKBuf, attnPqBuf, attnPhBuf, attnWBuf, vhBuf: MTLBuffer
    private let scratchA, scratchB, scratchC: MTLBuffer
    private let outHalfBuf: MTLBuffer
    private let encProjBuf: MTLBuffer

    static func compilePipelines() async throws -> [MTLComputePipelineState] {
        guard TinyASRPack.supportsMetal, let device = MTLCreateSystemDefaultDevice() else {
            throw TinyASRError.metalUnavailable
        }
        let opts = MTLCompileOptions()
        opts.languageVersion = .version4_0
        opts.mathMode = .fast
        guard let url = Bundle.module.url(forResource: "Zipformer", withExtension: "metal") else {
            throw TinyASRError.invalidModel("Metal kernels")
        }
        let src = try String(contentsOf: url, encoding: .utf8)
        let lib = try await device.makeLibrary(source: src, options: opts)
        return try await Kernel.compile(device: device, library: lib)
    }

    init(model tzf: TZFFile, pipelines: [MTLComputePipelineState]) throws {
        guard let device = pipelines.first?.device, let queue = device.makeCommandQueue() else {
            throw TinyASRError.metalUnavailable
        }
        self.queue = queue
        self.pipelines = pipelines
        try Task.checkCancellation()
        self.posDim = try tzf.dimension("pos_dim")
        let d0 = try tzf.dimension("encoder_dim.0")
        let nLangs = try tzf.dimension("n_langs")
        let nStacks = try tzf.dimension("n_stacks")
        guard posDim.isMultiple(of: 2), nStacks == 6, d0.isMultiple(of: 4), d0 <= 512 else {
            throw TinyASRError.invalidModel("encoder dimensions")
        }

        // The largest weight layout in the two pinned checkpoints fits in this page-aligned allocation.
        let arena = try WeightArena(device, capacity: 39_948_288)
        self.arena = arena

        func buffer(_ count: Int, shared: Bool = false) throws -> MTLBuffer {
            guard let buffer = device.makeBuffer(length: max(count, 256), options: shared ? .storageModeShared : .storageModePrivate)
            else { throw TinyASRError.metalUnavailable }
            return buffer
        }
        let unpackBytes = 2_048 * 512 * 2
        unpackBuffers = [try buffer(unpackBytes), try buffer(unpackBytes)]

        func interleaveRows<T>(_ src: [T], rowElems: Int, halfN: Int) -> [T] {
            var dst = src
            for k in 0..<(halfN / 4) {
                for r in 0..<4 {
                    let aStart = (k * 4 + r) * rowElems
                    let bStart = (halfN + k * 4 + r) * rowElems
                    let daStart = (k * 8 + r) * rowElems
                    let dbStart = (k * 8 + 4 + r) * rowElems
                    for c in 0..<rowElems {
                        dst[daStart + c] = src[aStart + c]
                        dst[dbStart + c] = src[bStart + c]
                    }
                }
            }
            return dst
        }

        func loadLin(_ name: String, bias: Bool = true, interleaveHalfN: Int? = nil) throws -> LinearWeights {
            let e = tzf.entry(name + ".weight")
            guard let N = e.dims.first, N > 0 else { throw TinyASRError.invalidModel("weight shape") }
            let K = e.dims.dropFirst().reduce(1, *)
            if let hn = interleaveHalfN {
                guard hn.isMultiple(of: 4), 2 * hn <= N else { throw TinyASRError.invalidModel("interleaved weight shape") }
            }
            if !name.contains("self_attn_weights.in_proj"), let q = tzf.nativeQ4(name + ".weight") {
                let codes: Int
                let scales: Int
                if let hn = interleaveHalfN {
                    codes = arena.appendInterleaved(tzf.data, range: q.codes, rowBytes: K / 2, halfN: hn, totalN: N)
                    scales = arena.appendInterleaved(tzf.data, range: q.scales, rowBytes: K / 32, halfN: hn, totalN: N)
                } else {
                    codes = arena.append(tzf.data, range: q.codes)
                    scales = arena.append(tzf.data, range: q.scales)
                }
                let biasOff: Int
                if bias {
                    var b = tzf.f32(name + ".bias")
                    if let hn = interleaveHalfN { b = interleaveRows(b, rowElems: 1, halfN: hn) }
                    biasOff = arena.append(b)
                } else {
                    biasOff = -1
                }
                return LinearWeights(scale: scales, wOff: codes, bOff: biasOff, N: N, K: K)
            }
            var w = tzf.f16(name + ".weight")
            if let hn = interleaveHalfN { w = interleaveRows(w, rowElems: K, halfN: hn) }
            let wOff = arena.append(w)
            let biasOff: Int
            if bias {
                var b = tzf.f32(name + ".bias")
                if let hn = interleaveHalfN { b = interleaveRows(b, rowElems: 1, halfN: hn) }
                biasOff = arena.append(b)
            } else {
                biasOff = -1
            }
            return LinearWeights(wOff: wOff, bOff: biasOff, N: N, K: K)
        }

        func permConv3(_ w: [Float16], cout: Int, cin: Int) -> [Float16] {
            let kk = 9 * cin
            var out = [Float16](repeating: 0, count: cout * kk)
            for j in 0..<cout {
                for p in 0..<kk {
                    let srcP = (p % cin) * 9 + (p / cin)
                    out[j * kk + p] = w[j * kk + srcP]
                }
            }
            return out
        }

        c0W = arena.append(permConv3(tzf.f16("encoder_embed.conv.0.weight"), cout: 8, cin: 1))
        c0B = arena.append(tzf.f32("encoder_embed.conv.0.bias"))
        let c1Perm = permConv3(tzf.f16("encoder_embed.conv.4.weight"), cout: 32, cin: 8)
        var c1Trans = [Float16](repeating: 0, count: 32 * 72)
        for oc in 0..<32 {
            for k in 0..<72 {
                c1Trans[k * 32 + oc] = c1Perm[oc * 72 + k]
            }
        }
        c1W = arena.append(c1Trans)
        c1B = arena.append(tzf.f32("encoder_embed.conv.4.bias"))
        c2Lin = LinearWeights(
            wOff: arena.append(permConv3(tzf.f16("encoder_embed.conv.7.weight"), cout: 128, cin: 32)),
            bOff: arena.append(tzf.f32("encoder_embed.conv.7.bias")),
            N: 128, K: 288
        )

        let dwRaw = tzf.f32("encoder_embed.convnext.depthwise_conv.weight")
        var dwTap = [Float](repeating: 0, count: 49 * 128)
        for c in 0..<128 { for k in 0..<49 { dwTap[k * 128 + c] = dwRaw[c * 49 + k] } }
        dwW = arena.append(dwTap)
        dwB = arena.append(tzf.f32("encoder_embed.convnext.depthwise_conv.bias"))
        pw1 = try loadLin("encoder_embed.convnext.pointwise_conv1")
        pw2 = try loadLin("encoder_embed.convnext.pointwise_conv2")
        guard pw1.N == 384, pw1.K == 128, pw2.N == 128, pw2.K == 384, pw1.scale == nil, pw2.scale == nil else {
            throw TinyASRError.invalidModel("convnext dimensions")
        }

        let eoRaw = tzf.f16("encoder_embed.out.weight")
        let ok = 19 * 128
        var eoPerm = [Float16](repeating: 0, count: d0 * ok)
        for j in 0..<d0 {
            for p in 0..<ok {
                let srcP = (p % 128) * 19 + (p / 128)
                eoPerm[j * ok + p] = eoRaw[j * ok + srcP]
            }
        }
        embOut = LinearWeights(wOff: arena.append(eoPerm), bOff: arena.append(tzf.f32("encoder_embed.out.bias")), N: d0, K: ok)
        embNormBias = arena.append(tzf.f32("encoder_embed.out_norm.bias"))
        embNormScale = exp(tzf.f32("encoder_embed.out_norm.log_scale")[0])

        let le = tzf.f32("lang_embed.weight")
        langVecs = (0..<nLangs).map { k in arena.append(Array(le[(k * d0)..<((k + 1) * d0)])) }

        func transposeF32(_ x: [Float], rows: Int, cols: Int) -> [Float] {
            var out = [Float](repeating: 0, count: x.count)
            for r in 0..<rows { for c in 0..<cols { out[c * rows + r] = x[r * cols + c] } }
            return out
        }

        func softmaxF32(_ x: [Float]) -> [Float] {
            let m = x.max() ?? 0
            let e = x.map { exp($0 - m) }
            let s = e.reduce(0, +)
            return e.map { $0 / s }
        }

        var loadedStacks: [StackWeights] = []
        for s in 0..<nStacks {
            try Task.checkCancellation()
            let dim = try tzf.dimension("encoder_dim.\(s)")
            let nl = try tzf.dimension("num_encoder_layers.\(s)")
            let ds = try tzf.dimension("downsampling_factor.\(s)")
            let heads = try tzf.dimension("num_heads.\(s)")
            let qd = try tzf.dimension("query_head_dim.\(s)")
            let pd = try tzf.dimension("pos_head_dim.\(s)")
            let vd = try tzf.dimension("value_head_dim.\(s)")
            let kernel = try tzf.dimension("cnn_module_kernel.\(s)")
            let halfK = kernel / 2 + 1
            let hid = 3 * dim / 4
            guard dim <= 512, dim.isMultiple(of: 4), hid.isMultiple(of: 4), qd == 32, pd == 4, vd == 12 else {
                throw TinyASRError.invalidModel("encoder layer dimensions")
            }
            let base = "encoder.encoders.\(s)" + (ds == 1 ? "" : ".encoder")

            var layers: [LayerWeights] = []
            for l in 0..<nl {
                let p = "\(base).layers.\(l)"
                func loadConv(_ cname: String) throws -> ConvolutionWeights {
                    let cp = "\(p).\(cname)"
                    let scRaw = tzf.f32("\(cp).depthwise_conv.chunkwise_conv_scale")
                    let halfSz = dim * kernel
                    var scTap = transposeF32(Array(scRaw[0..<halfSz]), rows: dim, cols: kernel)
                    scTap.append(contentsOf: transposeF32(Array(scRaw[halfSz..<(2 * halfSz)]), rows: dim, cols: kernel))
                    let cwTap = transposeF32(tzf.f32("\(cp).depthwise_conv.causal_conv.weight"), rows: dim, cols: halfK)
                    let cbVec = tzf.f32("\(cp).depthwise_conv.causal_conv.bias")
                    let kwTap = transposeF32(tzf.f32("\(cp).depthwise_conv.chunkwise_conv.weight"), rows: dim, cols: kernel)
                    let kbVec = tzf.f32("\(cp).depthwise_conv.chunkwise_conv.bias")
                    var combW = [Float](repeating: 0, count: halfK * dim)
                    for i in 0..<(halfK * dim) { combW[i] = kwTap[i] + cwTap[i] }
                    var combB = kbVec
                    for i in 0..<dim { combB[i] += cbVec[i] }
                    return ConvolutionWeights(
                        inProj: try loadLin("\(cp).in_proj", interleaveHalfN: dim),
                        causalW: arena.append(cwTap),
                        causalB: arena.append(cbVec),
                        chunkW: arena.append(kwTap),
                        chunkB: arena.append(kbVec),
                        scale: arena.append(scTap),
                        combW: arena.append(combW),
                        combB: arena.append(combB),
                        outProj: try loadLin("\(cp).out_proj"),
                        K: kernel
                    )
                }

                layers.append(
                    LayerWeights(
                        attnIn: try loadLin("\(p).self_attn_weights.in_proj"),
                        attnPos: try loadLin("\(p).self_attn_weights.linear_pos", bias: false),
                        ff1In: try loadLin("\(p).feed_forward1.in_proj"), ff1Out: try loadLin("\(p).feed_forward1.out_proj"),
                        ff2In: try loadLin("\(p).feed_forward2.in_proj"), ff2Out: try loadLin("\(p).feed_forward2.out_proj"),
                        ff3In: try loadLin("\(p).feed_forward3.in_proj"), ff3Out: try loadLin("\(p).feed_forward3.out_proj"),
                        nlIn: try loadLin("\(p).nonlin_attention.in_proj", interleaveHalfN: hid),
                        nlOut: try loadLin("\(p).nonlin_attention.out_proj"),
                        sa1In: try loadLin("\(p).self_attn1.in_proj"), sa1Out: try loadLin("\(p).self_attn1.out_proj"),
                        sa2In: try loadLin("\(p).self_attn2.in_proj"), sa2Out: try loadLin("\(p).self_attn2.out_proj"),
                        conv1: try loadConv("conv_module1"),
                        conv2: try loadConv("conv_module2"),
                        normBias: arena.append(tzf.f32("\(p).norm.bias")),
                        normScale: exp(tzf.f32("\(p).norm.log_scale")[0]),
                        bypass: arena.append(tzf.f32("\(p).bypass.bypass_scale")),
                        bypassMid: arena.append(tzf.f32("\(p).bypass_mid.bypass_scale")),
                        heads: heads, qd: qd, pd: pd, vd: vd, hid: hid
                    ))
            }
            let downW = ds > 1 ? arena.append(softmaxF32(tzf.f32("encoder.encoders.\(s).downsample.bias"))) : -1
            let combine = ds > 1 ? arena.append(tzf.f32("encoder.encoders.\(s).out_combiner.bypass_scale")) : -1
            loadedStacks.append(StackWeights(layers: layers, dim: dim, ds: ds, downW: downW, combine: combine))
        }
        self.stacks = loadedStacks
        self.outDownW = arena.append(softmaxF32(tzf.f32("encoder.downsample_output.bias")))
        self.joinerEncProj = try loadLin("joiner.encoder_proj")
        guard !arena.overflow else { throw TinyASRError.invalidModel("Metal weight layout") }

        let maxT0 = maxFrames - 2
        let maxT2 = (maxFrames - 7) / 2 + 2
        let maxTOut = (maxT2 + 1) / 2
        let maxDim = loadedStacks.map(\.dim).max() ?? 512

        // The embedding pass finishes before the first stack. Its two buffers can share the stack scratch heap.
        let embedC1Bytes = max((maxT2 + 2) * 39 * 32 * 2, maxT2 * 19 * 128 * 2)
        let embedC2Bytes = maxT2 * 19 * 128 * 2
        let yStackBytes = loadedStacks.filter { $0.ds > 1 }.map { ((maxT2 + $0.ds - 1) / $0.ds) * $0.dim * 2 }.max() ?? 256
        let maxHeadT =
            loadedStacks.map { st in
                let dt = (maxT2 + st.ds - 1) / st.ds
                let h = st.layers.map(\.heads).max() ?? 0
                return h * dt
            }.max() ?? 1
        let maxHeadNP =
            loadedStacks.map { st in
                let dt = (maxT2 + st.ds - 1) / st.ds
                let h = st.layers.map(\.heads).max() ?? 0
                return h * (2 * dt - 1)
            }.max() ?? 1
        let maxAttnWBytes =
            loadedStacks.map { st in
                let dt = (maxT2 + st.ds - 1) / st.ds
                let h = st.layers.map(\.heads).max() ?? 0
                return h * dt * dt * 2
            }.max() ?? 256
        let scratchABytes =
            loadedStacks.map { st in
                let dt = (maxT2 + st.ds - 1) / st.ds
                let maxN = st.layers.map { max($0.ff1In.N, $0.ff2In.N, $0.ff3In.N, st.dim, $0.hid) }.max() ?? st.dim
                return dt * maxN * 2
            }.max() ?? 256
        let scratchBBytes =
            loadedStacks.map { st in
                let dt = (maxT2 + st.ds - 1) / st.ds
                let maxN = st.layers.map { max(st.dim, $0.hid, $0.heads * $0.vd) }.max() ?? st.dim
                return dt * maxN * 2
            }.max() ?? 256
        let scratchCBytes =
            loadedStacks.map { st in
                let dt = (maxT2 + st.ds - 1) / st.ds
                let maxN = st.layers.map(\.hid).max() ?? st.dim
                return dt * maxN * 2
            }.max() ?? 256

        let stackSizes: [Int] = [
            maxT2 * maxDim * 2,  // curB
            maxT2 * loadedStacks[3].dim * 2,  // outs3
            maxT2 * loadedStacks[4].dim * 2,  // outs4
            maxT2 * loadedStacks[5].dim * 2,  // outs5
            yStackBytes,  // yStack
            yStackBytes,  // yStackWork
            maxHeadT * 32 * 2,  // attnQBuf
            maxHeadT * 32 * 2,  // attnKBuf
            maxHeadT * 4 * 2,  // attnPqBuf
            maxHeadNP * 4 * 2,  // attnPhBuf
            maxHeadT * 12 * 2,  // vhBuf
            scratchABytes,  // scratchA
            scratchBBytes,  // scratchB
            scratchCBytes,  // scratchC
            (maxTOut + 1) * 512 * 2,  // outHalfBuf
        ]

        func planOffsets(_ sizes: [Int]) -> ([Int], Int) {
            var offs: [Int] = []
            offs.reserveCapacity(sizes.count)
            var cur = 0
            for sz in sizes {
                let sa = device.heapBufferSizeAndAlign(length: max(sz, 256), options: .storageModePrivate)
                cur = (cur + sa.align - 1) & ~(sa.align - 1)
                offs.append(cur)
                cur += sa.size
            }
            return (offs, cur)
        }
        let (embedOffs, embedTotal) = planOffsets([embedC1Bytes, embedC2Bytes])
        let (stackOffs, stackTotal) = planOffsets(stackSizes)

        let hDesc = MTLHeapDescriptor()
        hDesc.type = .placement
        hDesc.storageMode = .private
        hDesc.hazardTrackingMode = .untracked
        hDesc.size = max(embedTotal, stackTotal)
        guard let heap = device.makeHeap(descriptor: hDesc) else {
            throw TinyASRError.metalUnavailable
        }
        self.scratchHeap = heap

        func heapBuffer(_ bytes: Int, offset: Int) throws -> MTLBuffer {
            guard let buf = heap.makeBuffer(length: max(bytes, 256), options: .storageModePrivate, offset: offset) else {
                throw TinyASRError.metalUnavailable
            }
            return buf
        }

        featsBuf = try buffer(maxFrames * 80 * 4, shared: true)
        let embedSharedBytes = max(maxT0 * 80 * 8 * 2, Self.embedSliceMax * 19 * 288 * 2)
        attnWBuf = try buffer(max(maxAttnWBytes, embedSharedBytes))
        c0Buf = attnWBuf
        col2Buf = attnWBuf

        c1Buf = try heapBuffer(embedC1Bytes, offset: embedOffs[0])
        dwBuf = c1Buf
        c2Buf = try heapBuffer(embedC2Bytes, offset: embedOffs[1])

        curA = try buffer(maxT2 * maxDim * 2)
        peBuf0 = try buffer((2 * maxT2) * posDim * 2)
        peBuf1 = try buffer((maxT2 + 4) * posDim * 2)
        peBuf2 = try buffer((maxT2 / 2 + 4) * posDim * 2)
        peBuf3 = try buffer((maxT2 / 4 + 4) * posDim * 2)

        curB = try heapBuffer(stackSizes[0], offset: stackOffs[0])
        outs3 = try heapBuffer(stackSizes[1], offset: stackOffs[1])
        outs4 = try heapBuffer(stackSizes[2], offset: stackOffs[2])
        outs5 = try heapBuffer(stackSizes[3], offset: stackOffs[3])
        yStack = try heapBuffer(stackSizes[4], offset: stackOffs[4])
        yStackWork = try heapBuffer(stackSizes[5], offset: stackOffs[5])
        attnQBuf = try heapBuffer(stackSizes[6], offset: stackOffs[6])
        attnKBuf = try heapBuffer(stackSizes[7], offset: stackOffs[7])
        attnPqBuf = try heapBuffer(stackSizes[8], offset: stackOffs[8])
        attnPhBuf = try heapBuffer(stackSizes[9], offset: stackOffs[9])
        vhBuf = try heapBuffer(stackSizes[10], offset: stackOffs[10])
        scratchA = try heapBuffer(stackSizes[11], offset: stackOffs[11])
        scratchB = try heapBuffer(stackSizes[12], offset: stackOffs[12])
        scratchC = try heapBuffer(stackSizes[13], offset: stackOffs[13])
        outHalfBuf = try heapBuffer(stackSizes[14], offset: stackOffs[14])

        encProjBuf = try buffer((maxTOut + 1) * 512 * 4, shared: true)
    }

    private subscript(kernel: Kernel) -> MTLComputePipelineState {
        pipelines[kernel.rawValue]
    }

    private func barrier(_ enc: MTLComputeCommandEncoder) {
        enc.memoryBarrier(scope: .buffers)
    }

    // Prefetch expands the next projection into the other slot while the GPU consumes the current one.
    // Each prefetched projection must cross a buffer barrier before the first read.
    private struct UnpackState {
        var activeSlot = 0
        var prefetchedSlot = -1
        var prefetchedOffset = -1
    }

    private func unpack(_ enc: MTLComputeCommandEncoder, _ lin: LinearWeights, scale: Int, slot: Int) {
        enc.setComputePipelineState(self[.unpack4])
        enc.setBuffer(arena.buffer, offset: lin.wOff, index: 0)
        enc.setBuffer(arena.buffer, offset: scale, index: 1)
        enc.setBuffer(unpackBuffers[slot], offset: 0, index: 2)
        enc.dispatchThreads(
            MTLSize(width: (lin.N * lin.K) >> 4, height: 1, depth: 1),
            threadsPerThreadgroup: MTLSize(width: 128, height: 1, depth: 1)
        )
    }

    private func prefetchQ4(_ enc: MTLComputeCommandEncoder, _ lin: LinearWeights?, state: inout UnpackState) {
        guard let lin, let scale = lin.scale else { return }
        if state.prefetchedOffset == lin.wOff { return }
        let slot = 1 - state.activeSlot
        if state.prefetchedSlot == slot {
            enc.memoryBarrier(resources: [unpackBuffers[slot]])
        }
        unpack(enc, lin, scale: scale, slot: slot)
        state.prefetchedSlot = slot
        state.prefetchedOffset = lin.wOff
    }

    private func resolveWeights(_ enc: MTLComputeCommandEncoder, _ lin: LinearWeights, state: inout UnpackState) -> (MTLBuffer, Int) {
        if let scale = lin.scale {
            if state.prefetchedOffset == lin.wOff {
                let slot = state.prefetchedSlot
                state.activeSlot = slot
                state.prefetchedSlot = -1
                state.prefetchedOffset = -1
                return (unpackBuffers[slot], 0)
            }
            let slot = 1 - state.activeSlot
            state.activeSlot = slot
            if state.prefetchedSlot == slot {
                state.prefetchedSlot = -1
                state.prefetchedOffset = -1
            }
            enc.memoryBarrier(resources: [unpackBuffers[slot]])
            unpack(enc, lin, scale: scale, slot: slot)
            enc.memoryBarrier(resources: [unpackBuffers[slot]])
            return (unpackBuffers[slot], 0)
        }
        return (arena.buffer, lin.wOff)
    }

    private func pickStdTile(M: Int, N: Int) -> (Kernel, Int, Int, Int) {
        if M > 1_000 && N >= 128 { return (.gemm32x64_4, 32, 64, 4) }
        if M <= 24 { return (.gemm8x32_1, 8, 32, 1) }
        if M <= 220 { return (.gemm16x32_2, 16, 32, 2) }
        if N >= 256 { return (.gemm32x64_4, 32, 64, 4) }
        return (.gemm32x32_4, 32, 32, 4)
    }

    private func pickTGKTile(M: Int, K: Int) -> (Kernel, Int, Int, Int) {
        if K >= 640 {
            let useK64 = (K & 63) == 0 && (K >> 6) >= 8
            if M <= 220 {
                return useK64 ? (.tgk8_64_s8, 8, 32, 8) : (.tgk8_32_s8, 8, 32, 8)
            }
            return useK64 ? (.tgk16_64_s8, 16, 32, 8) : (.tgk16_32_s8, 16, 32, 8)
        }
        let useK64 = (K & 63) == 0 && (K >> 6) >= 4 && (((K >> 6) & 3) == 0 || ((K >> 5) & 3) != 0)
        if M <= 128 {
            return useK64 ? (.tgk8_64_s4, 8, 32, 4) : (.tgk8_32_s4, 8, 32, 4)
        }
        return useK64 ? (.tgk16_64_s4, 16, 32, 4) : (.tgk16_32_s4, 16, 32, 4)
    }

    private func dispatchGemm(
        _ enc: MTLComputeCommandEncoder,
        X: MTLBuffer, lin: LinearWeights, out: MTLBuffer,
        M: Int, epilogue: Epilogue,
        xOff: Int = 0, outOff: Int = 0,
        orig: MTLBuffer? = nil, bscaleOff: Int = 0,
        state: inout UnpackState,
        nextQ4: LinearWeights? = nil
    ) {
        let N = lin.N
        let K = lin.K
        let hasBias = lin.bOff >= 0
        let (wBuf, wOff) = resolveWeights(enc, lin, state: &state)

        let forceTGK = (epilogue == .gated || epilogue == .nonlinAB)
        let useTGK = forceTGK || (epilogue != .swooshR && hasBias && M <= 960 && K >= 96 && (N & 3) == 0)

        let tile: Kernel, tm: Int, tn: Int, nsg: Int
        if useTGK {
            (tile, tm, tn, nsg) = pickTGKTile(M: M, K: K)
        } else {
            (tile, tm, tn, nsg) = pickStdTile(M: M, N: N)
        }

        enc.setComputePipelineState(self[tile])
        enc.setBuffer(X, offset: xOff, index: 0)
        enc.setBuffer(wBuf, offset: wOff, index: 1)
        enc.setBuffer(arena.buffer, offset: hasBias ? lin.bOff : 0, index: 2)
        enc.setBuffer(out, offset: outOff, index: 3)
        var gp = GemmParams(M: Int32(M), N: Int32(N), K: Int32(K), epilogue: epilogue.rawValue)
        enc.setBytes(&gp, length: MemoryLayout<GemmParams>.size, index: 4)
        enc.setBuffer(orig ?? out, offset: orig == nil ? outOff : 0, index: 5)
        enc.setBuffer(arena.buffer, offset: bscaleOff, index: 6)
        enc.dispatchThreadgroups(
            MTLSize(width: (N + tn - 1) / tn, height: (M + tm - 1) / tm, depth: 1),
            threadsPerThreadgroup: MTLSize(width: nsg * 32, height: 1, depth: 1)
        )
        prefetchQ4(enc, nextQ4, state: &state)
    }

    private func dispatchNonlinIn(
        _ enc: MTLComputeCommandEncoder,
        X: MTLBuffer, lin: LinearWeights, hid: Int,
        outXS: MTLBuffer, outC: MTLBuffer, M: Int,
        state: inout UnpackState
    ) {
        let K = lin.K
        let (wBuf, wOff) = resolveWeights(enc, lin, state: &state)
        let (tile, tm, tn, nsg) = pickTGKTile(M: M, K: K)
        let nAB = 2 * hid

        enc.setComputePipelineState(self[tile])
        enc.setBuffer(X, offset: 0, index: 0)
        enc.setBuffer(wBuf, offset: wOff, index: 1)
        enc.setBuffer(arena.buffer, offset: lin.bOff, index: 2)
        enc.setBuffer(outXS, offset: 0, index: 3)
        var gpAB = GemmParams(M: Int32(M), N: Int32(nAB), K: Int32(K), epilogue: Epilogue.nonlinAB.rawValue)
        enc.setBytes(&gpAB, length: MemoryLayout<GemmParams>.size, index: 4)
        enc.setBuffer(outXS, offset: 0, index: 5)
        enc.setBuffer(arena.buffer, offset: 0, index: 6)
        enc.dispatchThreadgroups(
            MTLSize(width: (nAB + tn - 1) / tn, height: (M + tm - 1) / tm, depth: 1),
            threadsPerThreadgroup: MTLSize(width: nsg * 32, height: 1, depth: 1)
        )

        enc.setBuffer(X, offset: 0, index: 0)
        enc.setBuffer(wBuf, offset: wOff + nAB * K * 2, index: 1)
        enc.setBuffer(arena.buffer, offset: lin.bOff + nAB * 4, index: 2)
        enc.setBuffer(outC, offset: 0, index: 3)
        var gpC = GemmParams(M: Int32(M), N: Int32(hid), K: Int32(K), epilogue: Epilogue.store.rawValue)
        enc.setBytes(&gpC, length: MemoryLayout<GemmParams>.size, index: 4)
        enc.setBuffer(outC, offset: 0, index: 5)
        enc.setBuffer(arena.buffer, offset: 0, index: 6)
        enc.dispatchThreadgroups(
            MTLSize(width: (hid + tn - 1) / tn, height: (M + tm - 1) / tm, depth: 1),
            threadsPerThreadgroup: MTLSize(width: nsg * 32, height: 1, depth: 1)
        )
    }

    private func concatenate(_ enc: MTLComputeCommandEncoder, T2: Int, TOut: Int) {
        enc.setComputePipelineState(self[.concatOut])
        enc.setBuffer(outs5, offset: 0, index: 0)
        enc.setBuffer(outs4, offset: 0, index: 1)
        enc.setBuffer(outs3, offset: 0, index: 2)
        enc.setBuffer(arena.buffer, offset: outDownW, index: 3)
        enc.setBuffer(outHalfBuf, offset: 0, index: 5)
        var tv = Int32(T2), dtv = Int32(TOut)
        enc.setBytes(&tv, length: 4, index: 6)
        enc.setBytes(&dtv, length: 4, index: 7)
        enc.dispatchThreads(
            MTLSize(width: 128, height: TOut, depth: 1),
            threadsPerThreadgroup: MTLSize(width: 64, height: 4, depth: 1))
    }

    func encode(_ feats: ArraySlice<Float>, language lang: Int, whileEncoding: () throws -> Void) throws -> [Float] {
        let tFbank = feats.count / 80
        guard (9...maxFrames).contains(tFbank), feats.count.isMultiple(of: 80), langVecs.indices.contains(lang)
        else { throw TinyASRError.invalidAudio }
        try Task.checkCancellation()
        try feats.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { throw TinyASRError.invalidAudio }
            memcpy(featsBuf.contents(), base, tFbank * 80 * 4)
        }

        let T0 = tFbank - 2
        let T1 = (T0 - 3) / 2 + 1
        let T2 = T1 - 2
        let TOut = (T2 + 1) / 2

        guard let cb = queue.makeCommandBuffer(),
            let enc = cb.makeComputeCommandEncoder(dispatchType: .concurrent)
        else {
            throw TinyASRError.metalUnavailable
        }
        var unpackState = UnpackState()

        let dts = [T2, (T2 + 1) / 2, (T2 + 3) / 4, (T2 + 7) / 8]
        let peBufs = [peBuf0, peBuf1, peBuf2, peBuf3]
        for idx in 0..<4 {
            let np = 2 * dts[idx] - 1
            enc.setComputePipelineState(self[.relPE])
            enc.setBuffer(peBufs[idx], offset: 0, index: 0)
            var tv = Int32(dts[idx]), pdv = Int32(posDim)
            enc.setBytes(&tv, length: 4, index: 1)
            enc.setBytes(&pdv, length: 4, index: 2)
            enc.dispatchThreads(
                MTLSize(width: np, height: 1, depth: 1),
                threadsPerThreadgroup: MTLSize(width: min(np, 128), height: 1, depth: 1))
        }

        do {
            enc.setComputePipelineState(self[.convC0])
            enc.setBuffer(featsBuf, offset: 0, index: 0)
            enc.setBuffer(arena.buffer, offset: c0W, index: 1)
            enc.setBuffer(arena.buffer, offset: c0B, index: 2)
            enc.setBuffer(c0Buf, offset: 0, index: 3)
            var cp = Conv2dParams(tin: Int32(tFbank), fin: 80, tout: Int32(T0), fout: 80)
            enc.setBytes(&cp, length: MemoryLayout<Conv2dParams>.size, index: 4)
            enc.dispatchThreads(
                MTLSize(width: 80, height: T0, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
        }
        enc.memoryBarrier(resources: [c0Buf])
        do {
            enc.setComputePipelineState(self[.convC1])
            enc.setBuffer(c0Buf, offset: 0, index: 0)
            enc.setBuffer(arena.buffer, offset: c1W, index: 1)
            enc.setBuffer(arena.buffer, offset: c1B, index: 2)
            enc.setBuffer(c1Buf, offset: 0, index: 3)
            var cp = Conv2dParams(tin: Int32(T0), fin: 80, tout: Int32(T1), fout: 39)
            enc.setBytes(&cp, length: MemoryLayout<Conv2dParams>.size, index: 4)
            enc.dispatchThreadgroups(
                MTLSize(width: (39 + 3) / 4, height: (T1 + 3) / 4, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 128, height: 1, depth: 1))
        }
        barrier(enc)

        let embedSlice = T2 <= Self.embedSliceMax ? T2 : (T2 + 1) / 2
        var tStart = 0
        while tStart < T2 {
            let sliceT = min(embedSlice, T2 - tStart)
            enc.setComputePipelineState(self[.im2ColC2])
            enc.setBuffer(c1Buf, offset: tStart * 39 * 32 * 2, index: 0)
            enc.setBuffer(col2Buf, offset: 0, index: 1)
            var cp = Conv2dParams(tin: Int32(sliceT + 2), fin: 39, tout: Int32(sliceT), fout: 19)
            enc.setBytes(&cp, length: MemoryLayout<Conv2dParams>.size, index: 2)
            enc.dispatchThreads(
                MTLSize(width: 8, height: 19, depth: sliceT),
                threadsPerThreadgroup: MTLSize(width: 8, height: 19, depth: 1))
            barrier(enc)
            dispatchGemm(
                enc, X: col2Buf, lin: c2Lin, out: c2Buf, M: sliceT * 19, epilogue: .swooshR,
                outOff: tStart * 19 * 128 * 2, state: &unpackState)
            barrier(enc)
            tStart += sliceT
        }

        do {
            enc.setComputePipelineState(self[.convNextDW])
            enc.setBuffer(c2Buf, offset: 0, index: 0)
            enc.setBuffer(arena.buffer, offset: dwW, index: 1)
            enc.setBuffer(arena.buffer, offset: dwB, index: 2)
            enc.setBuffer(dwBuf, offset: 0, index: 3)
            var tv = Int32(T2)
            enc.setBytes(&tv, length: 4, index: 4)
            enc.dispatchThreadgroups(
                MTLSize(width: 8, height: (T2 + 7) / 8, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 96, height: 1, depth: 1))
        }
        barrier(enc)

        do {
            let mPW = T2 * 19
            enc.setComputePipelineState(self[.convNextPWFused])
            enc.setBuffer(dwBuf, offset: 0, index: 0)
            enc.setBuffer(arena.buffer, offset: pw1.wOff, index: 1)
            enc.setBuffer(arena.buffer, offset: pw1.bOff, index: 2)
            enc.setBuffer(arena.buffer, offset: pw2.wOff, index: 3)
            enc.setBuffer(arena.buffer, offset: pw2.bOff, index: 4)
            enc.setBuffer(c2Buf, offset: 0, index: 5)
            var mv = Int32(mPW)
            enc.setBytes(&mv, length: 4, index: 6)
            enc.dispatchThreadgroups(
                MTLSize(width: 1, height: (mPW + 15) / 16, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 64, height: 1, depth: 1))
        }
        barrier(enc)

        dispatchGemm(enc, X: c2Buf, lin: embOut, out: curA, M: T2, epilogue: .store, state: &unpackState)
        barrier(enc)
        do {
            enc.setComputePipelineState(self[.biasNorm])
            enc.setBuffer(curA, offset: 0, index: 0)
            enc.setBuffer(arena.buffer, offset: embNormBias, index: 1)
            enc.setBuffer(curA, offset: 0, index: 2)
            enc.setBuffer(arena.buffer, offset: langVecs[lang], index: 3)
            var np = NormParams(T: Int32(T2), D: Int32(stacks[0].dim), scale: embNormScale, mode: 1)
            enc.setBytes(&np, length: MemoryLayout<NormParams>.size, index: 4)
            enc.dispatchThreadgroups(
                MTLSize(width: T2, height: 1, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 32, height: 1, depth: 1))
            prefetchQ4(enc, stacks[0].layers.first?.ff1In, state: &unpackState)
        }
        barrier(enc)

        var curBuf = curA
        var cd = stacks[0].dim
        let peForStack = [peBuf0, peBuf1, peBuf2, peBuf3, peBuf2, peBuf1]

        for (sIdx, st) in stacks.enumerated() {
            let sd = st.dim
            let sd4 = sd >> 2
            let dt: Int
            var xIn: MTLBuffer
            var xWork: MTLBuffer
            if st.ds == 1 {
                if sd != cd {
                    let dstBuf = (curBuf === curA) ? curB : curA
                    enc.setComputePipelineState(self[.convertCh])
                    enc.setBuffer(curBuf, offset: 0, index: 0)
                    enc.setBuffer(dstBuf, offset: 0, index: 1)
                    var cp = ConvertChParams(T: Int32(T2), D_in: Int32(cd), D_out: Int32(sd))
                    enc.setBytes(&cp, length: MemoryLayout<ConvertChParams>.size, index: 2)
                    enc.dispatchThreads(
                        MTLSize(width: sd4, height: T2, depth: 1),
                        threadsPerThreadgroup: MTLSize(width: min(sd4, 64), height: 4, depth: 1))
                    curBuf = dstBuf
                    cd = sd
                    prefetchQ4(enc, st.layers.first?.ff1In, state: &unpackState)
                    barrier(enc)
                }
                dt = T2
                xIn = curBuf
                xWork = (curBuf === curA) ? curB : curA
            } else {
                dt = (T2 + st.ds - 1) / st.ds
                let srcForDown = curBuf
                let inDimForDown = cd
                if sd != cd {
                    let dstBuf = (curBuf === curA) ? curB : curA
                    enc.setComputePipelineState(self[.convertCh])
                    enc.setBuffer(curBuf, offset: 0, index: 0)
                    enc.setBuffer(dstBuf, offset: 0, index: 1)
                    var cp = ConvertChParams(T: Int32(T2), D_in: Int32(cd), D_out: Int32(sd))
                    enc.setBytes(&cp, length: MemoryLayout<ConvertChParams>.size, index: 2)
                    enc.dispatchThreads(
                        MTLSize(width: sd4, height: T2, depth: 1),
                        threadsPerThreadgroup: MTLSize(width: min(sd4, 64), height: 4, depth: 1))
                    curBuf = dstBuf
                    cd = sd
                }
                enc.setComputePipelineState(self[.down])
                enc.setBuffer(srcForDown, offset: 0, index: 0)
                enc.setBuffer(arena.buffer, offset: st.downW, index: 1)
                enc.setBuffer(yStack, offset: 0, index: 2)
                var dp = DownParams(T: Int32(T2), DT: Int32(dt), D: Int32(sd), ds: Int32(st.ds), D_in: Int32(inDimForDown))
                enc.setBytes(&dp, length: MemoryLayout<DownParams>.size, index: 3)
                enc.dispatchThreads(
                    MTLSize(width: sd4, height: dt, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: min(sd4, 64), height: 4, depth: 1))
                xIn = yStack
                xWork = yStackWork
                prefetchQ4(enc, st.layers.first?.ff1In, state: &unpackState)
                barrier(enc)
            }

            let peBuf = peForStack[sIdx]
            let np = 2 * dt - 1

            for (lIdx, layer) in st.layers.enumerated() {
                let nextLayerFF1: LinearWeights? = (lIdx + 1 < st.layers.count) ? st.layers[lIdx + 1].ff1In : nil

                do {
                    let big = dt > 128
                    let tile: Kernel = big ? .tgkAttnIn16_32 : .tgkAttnIn8_32
                    let tm = big ? 16 : 8
                    enc.setComputePipelineState(self[tile])
                    enc.setBuffer(xIn, offset: 0, index: 0)
                    enc.setBuffer(arena.buffer, offset: layer.attnIn.wOff, index: 1)
                    enc.setBuffer(arena.buffer, offset: layer.attnIn.bOff, index: 2)
                    enc.setBuffer(attnQBuf, offset: 0, index: 3)
                    enc.setBuffer(attnKBuf, offset: 0, index: 4)
                    enc.setBuffer(attnPqBuf, offset: 0, index: 5)
                    var aip = AttnInParams(
                        M: Int32(dt), N: Int32(layer.attnIn.N), K: Int32(layer.attnIn.K), qdim: Int32(layer.heads * layer.qd))
                    enc.setBytes(&aip, length: MemoryLayout<AttnInParams>.size, index: 6)
                    enc.dispatchThreadgroups(
                        MTLSize(width: (layer.attnIn.N + 31) / 32, height: (dt + tm - 1) / tm, depth: 1),
                        threadsPerThreadgroup: MTLSize(width: 128, height: 1, depth: 1)
                    )
                }
                dispatchGemm(enc, X: peBuf, lin: layer.attnPos, out: attnPhBuf, M: np, epilogue: .positions, state: &unpackState)
                dispatchGemm(
                    enc, X: xIn, lin: layer.ff1In, out: scratchA, M: dt, epilogue: .swooshL, state: &unpackState, nextQ4: layer.ff1Out)
                barrier(enc)

                var ap = AttnParams(
                    T: Int32(dt), H: Int32(layer.heads), qd: Int32(layer.qd), pd: Int32(layer.pd), W_in: Int32(layer.attnIn.N))
                if dt <= 128 {
                    enc.setComputePipelineState(self[.attnSoftQKP])
                    enc.setBuffer(attnQBuf, offset: 0, index: 0)
                    enc.setBuffer(attnKBuf, offset: 0, index: 1)
                    enc.setBuffer(attnPqBuf, offset: 0, index: 2)
                    enc.setBuffer(attnPhBuf, offset: 0, index: 3)
                    enc.setBuffer(attnWBuf, offset: 0, index: 4)
                    enc.setBytes(&ap, length: MemoryLayout<AttnParams>.size, index: 5)
                    enc.dispatchThreadgroups(
                        MTLSize(width: dt, height: layer.heads, depth: 1),
                        threadsPerThreadgroup: MTLSize(width: 64, height: 1, depth: 1))
                } else {
                    let big = dt >= 320
                    enc.setComputePipelineState(big ? self[.attnQK64x64] : self[.attnQK32x32])
                    enc.setBuffer(attnQBuf, offset: 0, index: 0)
                    enc.setBuffer(attnKBuf, offset: 0, index: 1)
                    enc.setBuffer(attnPqBuf, offset: 0, index: 2)
                    enc.setBuffer(attnPhBuf, offset: 0, index: 3)
                    enc.setBuffer(attnWBuf, offset: 0, index: 4)
                    enc.setBytes(&ap, length: MemoryLayout<AttnParams>.size, index: 5)
                    let (tm, tn, nsg) = big ? (64, 64, 4) : (32, 32, 2)
                    enc.dispatchThreadgroups(
                        MTLSize(width: (dt + tn - 1) / tn, height: (dt + tm - 1) / tm, depth: layer.heads),
                        threadsPerThreadgroup: MTLSize(width: nsg * 32, height: 1, depth: 1)
                    )
                }
                dispatchGemm(
                    enc, X: scratchA, lin: layer.ff1Out, out: xWork, M: dt, epilogue: .residualCopy,
                    orig: xIn, state: &unpackState, nextQ4: layer.nlIn)
                barrier(enc)

                if dt > 128 {
                    enc.setComputePipelineState(self[.attnRowSoft])
                    enc.setBuffer(attnWBuf, offset: 0, index: 0)
                    enc.setBytes(&ap, length: MemoryLayout<AttnParams>.size, index: 1)
                    let tpg = dt <= 256 ? 64 : 128
                    enc.dispatchThreadgroups(
                        MTLSize(width: dt, height: layer.heads, depth: 1),
                        threadsPerThreadgroup: MTLSize(width: tpg, height: 1, depth: 1))
                }
                dispatchNonlinIn(
                    enc, X: xWork, lin: layer.nlIn, hid: layer.hid, outXS: scratchB, outC: scratchA, M: dt, state: &unpackState)
                barrier(enc)

                do {
                    let (pipe, tm, tn, nsg): (MTLComputePipelineState, Int, Int, Int) =
                        dt < 64
                        ? (self[.nonlinWV16], 16, 32, 2)
                        : (dt <= 240
                            ? (self[.nlwvTGK8_32], 8, 32, 4)
                            : (dt <= 640 ? (self[.nlwvTGK16_64], 16, 32, 4) : (self[.nlwvTGK16_64_8], 16, 32, 8)))
                    enc.setComputePipelineState(pipe)
                    enc.setBuffer(attnWBuf, offset: 0, index: 0)
                    enc.setBuffer(scratchB, offset: 0, index: 1)
                    enc.setBuffer(scratchA, offset: 0, index: 2)
                    enc.setBuffer(scratchC, offset: 0, index: 3)
                    var gp = GemmParams(M: Int32(dt), N: Int32(layer.hid), K: Int32(dt))
                    enc.setBytes(&gp, length: MemoryLayout<GemmParams>.size, index: 4)
                    enc.dispatchThreadgroups(
                        MTLSize(width: (layer.hid + tn - 1) / tn, height: (dt + tm - 1) / tm, depth: 1),
                        threadsPerThreadgroup: MTLSize(width: nsg * 32, height: 1, depth: 1))
                    prefetchQ4(enc, layer.nlOut, state: &unpackState)
                }
                barrier(enc)
                dispatchGemm(
                    enc, X: scratchC, lin: layer.nlOut, out: xWork, M: dt, epilogue: .residual, state: &unpackState, nextQ4: layer.sa1In
                )
                barrier(enc)

                dispatchGemm(enc, X: xWork, lin: layer.sa1In, out: vhBuf, M: dt, epilogue: .values, state: &unpackState)
                barrier(enc)
                do {
                    let useTGK = dt > 128
                    let pipe = useTGK ? self[.saWVTGK16] : self[.saWV16]
                    let nsg = useTGK ? 4 : 1
                    enc.setComputePipelineState(pipe)
                    enc.setBuffer(attnWBuf, offset: 0, index: 0)
                    enc.setBuffer(vhBuf, offset: 0, index: 1)
                    enc.setBuffer(scratchB, offset: 0, index: 2)
                    var sp = SAApplyParams(T: Int32(dt), H: Int32(layer.heads), vd: Int32(layer.vd))
                    enc.setBytes(&sp, length: MemoryLayout<SAApplyParams>.size, index: 3)
                    enc.dispatchThreadgroups(
                        MTLSize(width: (dt + 15) / 16, height: layer.heads, depth: 1),
                        threadsPerThreadgroup: MTLSize(width: nsg * 32, height: 1, depth: 1))
                    prefetchQ4(enc, layer.sa1Out, state: &unpackState)
                }
                barrier(enc)
                dispatchGemm(
                    enc, X: scratchB, lin: layer.sa1Out, out: xWork, M: dt, epilogue: .residual, state: &unpackState,
                    nextQ4: layer.conv1.inProj)
                barrier(enc)

                dispatchGemm(enc, X: xWork, lin: layer.conv1.inProj, out: scratchA, M: dt, epilogue: .gated, state: &unpackState)
                barrier(enc)
                do {
                    enc.setComputePipelineState(self[.zipConvDW])
                    enc.setBuffer(scratchA, offset: 0, index: 0)
                    enc.setBuffer(arena.buffer, offset: layer.conv1.causalW, index: 1)
                    enc.setBuffer(arena.buffer, offset: layer.conv1.causalB, index: 2)
                    enc.setBuffer(arena.buffer, offset: layer.conv1.chunkW, index: 3)
                    enc.setBuffer(arena.buffer, offset: layer.conv1.chunkB, index: 4)
                    enc.setBuffer(arena.buffer, offset: layer.conv1.scale, index: 5)
                    enc.setBuffer(arena.buffer, offset: layer.conv1.combW, index: 6)
                    enc.setBuffer(arena.buffer, offset: layer.conv1.combB, index: 7)
                    enc.setBuffer(scratchB, offset: 0, index: 8)
                    var dp = DWConvParams(T: Int32(dt), D: Int32(sd), K: Int32(layer.conv1.K))
                    enc.setBytes(&dp, length: MemoryLayout<DWConvParams>.size, index: 9)
                    enc.dispatchThreads(
                        MTLSize(width: sd4, height: dt, depth: 1),
                        threadsPerThreadgroup: MTLSize(width: min(sd4, 64), height: 4, depth: 1))
                    prefetchQ4(enc, layer.conv1.outProj, state: &unpackState)
                }
                barrier(enc)
                dispatchGemm(
                    enc, X: scratchB, lin: layer.conv1.outProj, out: xWork, M: dt, epilogue: .residual, state: &unpackState,
                    nextQ4: layer.ff2In)
                barrier(enc)

                dispatchGemm(
                    enc, X: xWork, lin: layer.ff2In, out: scratchA, M: dt, epilogue: .swooshL, state: &unpackState, nextQ4: layer.ff2Out
                )
                barrier(enc)
                dispatchGemm(
                    enc, X: scratchA, lin: layer.ff2Out, out: xWork, M: dt, epilogue: .bypass,
                    orig: xIn, bscaleOff: layer.bypassMid, state: &unpackState, nextQ4: layer.sa2In)
                barrier(enc)

                dispatchGemm(enc, X: xWork, lin: layer.sa2In, out: vhBuf, M: dt, epilogue: .values, state: &unpackState)
                barrier(enc)
                do {
                    let useTGK = dt > 128
                    let pipe = useTGK ? self[.saWVTGK16] : self[.saWV16]
                    let nsg = useTGK ? 4 : 1
                    enc.setComputePipelineState(pipe)
                    enc.setBuffer(attnWBuf, offset: 0, index: 0)
                    enc.setBuffer(vhBuf, offset: 0, index: 1)
                    enc.setBuffer(scratchB, offset: 0, index: 2)
                    var sp = SAApplyParams(T: Int32(dt), H: Int32(layer.heads), vd: Int32(layer.vd))
                    enc.setBytes(&sp, length: MemoryLayout<SAApplyParams>.size, index: 3)
                    enc.dispatchThreadgroups(
                        MTLSize(width: (dt + 15) / 16, height: layer.heads, depth: 1),
                        threadsPerThreadgroup: MTLSize(width: nsg * 32, height: 1, depth: 1))
                    prefetchQ4(enc, layer.sa2Out, state: &unpackState)
                }
                barrier(enc)
                dispatchGemm(
                    enc, X: scratchB, lin: layer.sa2Out, out: xWork, M: dt, epilogue: .residual, state: &unpackState,
                    nextQ4: layer.conv2.inProj)
                barrier(enc)

                dispatchGemm(enc, X: xWork, lin: layer.conv2.inProj, out: scratchA, M: dt, epilogue: .gated, state: &unpackState)
                barrier(enc)
                do {
                    enc.setComputePipelineState(self[.zipConvDW])
                    enc.setBuffer(scratchA, offset: 0, index: 0)
                    enc.setBuffer(arena.buffer, offset: layer.conv2.causalW, index: 1)
                    enc.setBuffer(arena.buffer, offset: layer.conv2.causalB, index: 2)
                    enc.setBuffer(arena.buffer, offset: layer.conv2.chunkW, index: 3)
                    enc.setBuffer(arena.buffer, offset: layer.conv2.chunkB, index: 4)
                    enc.setBuffer(arena.buffer, offset: layer.conv2.scale, index: 5)
                    enc.setBuffer(arena.buffer, offset: layer.conv2.combW, index: 6)
                    enc.setBuffer(arena.buffer, offset: layer.conv2.combB, index: 7)
                    enc.setBuffer(scratchB, offset: 0, index: 8)
                    var dp = DWConvParams(T: Int32(dt), D: Int32(sd), K: Int32(layer.conv2.K))
                    enc.setBytes(&dp, length: MemoryLayout<DWConvParams>.size, index: 9)
                    enc.dispatchThreads(
                        MTLSize(width: sd4, height: dt, depth: 1),
                        threadsPerThreadgroup: MTLSize(width: min(sd4, 64), height: 4, depth: 1))
                    prefetchQ4(enc, layer.conv2.outProj, state: &unpackState)
                }
                barrier(enc)
                dispatchGemm(
                    enc, X: scratchB, lin: layer.conv2.outProj, out: xWork, M: dt, epilogue: .residual, state: &unpackState,
                    nextQ4: layer.ff3In)
                barrier(enc)

                dispatchGemm(
                    enc, X: xWork, lin: layer.ff3In, out: scratchA, M: dt, epilogue: .swooshL, state: &unpackState, nextQ4: layer.ff3Out
                )
                barrier(enc)
                dispatchGemm(enc, X: scratchA, lin: layer.ff3Out, out: xWork, M: dt, epilogue: .residual, state: &unpackState)
                barrier(enc)

                do {
                    enc.setComputePipelineState(self[.biasNorm])
                    enc.setBuffer(xWork, offset: 0, index: 0)
                    enc.setBuffer(arena.buffer, offset: layer.normBias, index: 1)
                    enc.setBuffer(xIn, offset: 0, index: 2)
                    enc.setBuffer(arena.buffer, offset: layer.bypass, index: 3)
                    var np = NormParams(T: Int32(dt), D: Int32(sd), scale: layer.normScale, mode: 2)
                    enc.setBytes(&np, length: MemoryLayout<NormParams>.size, index: 4)
                    enc.dispatchThreadgroups(
                        MTLSize(width: dt, height: 1, depth: 1),
                        threadsPerThreadgroup: MTLSize(width: 32, height: 1, depth: 1))
                    prefetchQ4(enc, nextLayerFF1, state: &unpackState)
                }
                barrier(enc)
                swap(&xIn, &xWork)
            }

            if st.ds == 1 {
                curBuf = xIn
            } else {
                let targetBuf: MTLBuffer =
                    switch sIdx {
                    case 3: outs3
                    case 4: outs4
                    case 5: outs5
                    default: (curBuf === curA) ? curB : curA
                    }
                enc.setComputePipelineState(self[.upCombine])
                enc.setBuffer(curBuf, offset: 0, index: 0)
                enc.setBuffer(xIn, offset: 0, index: 1)
                enc.setBuffer(arena.buffer, offset: st.combine, index: 2)
                enc.setBuffer(targetBuf, offset: 0, index: 3)
                var dp = DownParams(T: Int32(T2), DT: Int32(dt), D: Int32(sd), ds: Int32(st.ds), D_in: Int32(sd))
                enc.setBytes(&dp, length: MemoryLayout<DownParams>.size, index: 4)
                enc.dispatchThreads(
                    MTLSize(width: sd4, height: T2, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: min(sd4, 64), height: 4, depth: 1))
                curBuf = targetBuf
                barrier(enc)
            }
        }

        concatenate(enc, T2: T2, TOut: TOut)
        barrier(enc)
        dispatchGemm(enc, X: outHalfBuf, lin: joinerEncProj, out: encProjBuf, M: TOut, epilogue: .storeF32, state: &unpackState)
        enc.endEncoding()
        try Task.checkCancellation()
        cb.commit()
        do {
            defer { cb.waitUntilCompleted() }
            try whileEncoding()
        }
        if let error = cb.error { throw error }
        guard cb.status == .completed else { throw TinyASRError.inferenceFailed }
        try Task.checkCancellation()
        let output = encProjBuf.contents().assumingMemoryBound(to: Float.self)
        return Array(UnsafeBufferPointer(start: output, count: TOut * 512))
    }
}
#endif
