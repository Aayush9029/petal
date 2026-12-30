import Accelerate
import Foundation
import Metal

/// Cohere Transcribe 2.0 Nano on the GPU: audio in, text out. Not thread-safe; one transcription at a time.
public final class Engine {
    public enum Mode: String { case verbatim, clean }

    public struct Timing {
        public var mel: Double = 0, encoder: Double = 0, decoder: Double = 0, cpuEncode: Double = 0, tokens = 0, steps = 0
        public var total: Double { mel + encoder + decoder }
        public init() {}
        mutating func add(_ t: Timing) {
            mel += t.mel; encoder += t.encoder; decoder += t.decoder; cpuEncode += t.cpuEncode
            tokens += t.tokens; steps += t.steps
        }
    }

    let gpu: GPU
    public let model: Model
    public var device: MTLDevice { gpu.device }
    private let detok: Detokenizer
    /// When set, every operation is timed on the GPU (slower; for finding where the time goes).
    public var profiler: Profiler?
    private let cfg: Model.Config

    static let maxClipSeconds = 35.0
    private let maxFrames: Int, maxT1: Int, maxT2: Int, maxT3: Int, maxLen: Int

    private let audioBuf, melBuf, melStats, melTw, melBinRange, convW, sub0, sub1, sub1p, sub2, sub2p: MTLBuffer
    private let x, xn, h, qkv, ah, g, g2, enc: MTLBuffer
    private let encCosSin, decCosSin: MTLBuffer
    private let crossKV, crossKVW, crossKNW, xd, dqkv, dah, dq, dh, logits, cacheK, cacheV, tokens, state, indirectArgs: MTLBuffer
    // A completion word belongs to a single command until the CPU observes its result.
    private let doneFlags: [MTLBuffer]
    private let copyDone: MTLComputePipelineState
    private static let serialDoneByteOffset = MemoryLayout<Int32>.stride
    private static let batchDoneByteOffset = 2 * MemoryLayout<Int32>.stride
    /// Decoder rows fed per step at most (Kernels.metal MAX_ROWS): the first step feeds the whole prompt.
    static let maxRows = 8
    // With fewer than three active chunks, serial decoding is as fast and uses less memory.
    private static let minBatch = 3
    private static let maxBatch = maxRows
    private var packed: MTLBuffer!
    private var dec: DecoderRefs!
    private var encRefs: EncoderRefs!
    private let supportsBatchDecode: Bool
    private lazy var batchCore = makeBatchCore()
    private lazy var batch4Mats = makeBatchMatSet(nv: 4)
    private lazy var batch8Mats = makeBatchMatSet(nv: 8)

    /// `int4`: decoder roles stored at 4 bits; the rest are int8. All 4-bit scores the same as fp16 (see README, Accuracy)
    /// and reads 37% fewer bytes per token than int8.
    /// `rows`: rows per simdgroup in a role's matrix-vector product (tuning).
    public init(folder: URL = Model.defaultFolder, int4: Set<Role> = Set(Role.allCases), rows: [Role: Int] = [:]) throws {
        gpu = try GPU()
        model = try Model(device: gpu.device, folder: folder)
        cfg = model.config
        detok = try Detokenizer(folder: folder)

        maxFrames = Int(Engine.maxClipSeconds * 16000) / cfg.mel.hop + 1
        maxT1 = (maxFrames - 1) / 2 + 1
        maxT2 = (maxT1 - 1) / 2 + 1
        maxT3 = (maxT2 - 1) / 2 + 1
        maxLen = cfg.max_length
        let D = cfg.encoder.dim, F = cfg.encoder.ffn, DD = cfg.decoder.dim, L = cfg.decoder.layers
        let device = gpu.device
        func b(_ n: Int) -> MTLBuffer { device.makeBuffer(length: max(n, 16), options: .storageModeShared)! }
        func bp(_ n: Int) -> MTLBuffer { device.makeBuffer(length: max(n, 16), options: .storageModePrivate)! }
        audioBuf = b(Int(Engine.maxClipSeconds * 16000 + 16000) * 4)
        melBuf = b(maxFrames * 128 * 4)
        melStats = b(128 * 8)
        // 512-point real FFT twiddles W_512^k for k in 0..<256, plus sparse [kStart, kEnd) per mel bin
        let nFft = cfg.mel.n_fft, nb = nFft / 2 + 1
        var tw = [SIMD2<Float>](repeating: .zero, count: nFft / 2)
        for k in 0..<(nFft / 2) {
            let a = -2.0 * Double.pi * Double(k) / Double(nFft)
            tw[k] = SIMD2<Float>(Float(cos(a)), Float(sin(a)))
        }
        melTw = device.makeBuffer(bytes: tw, length: tw.count * 8)!
        let filters = model.floats("mel.filters")
        var binRanges = [SIMD2<Int32>](repeating: .zero, count: cfg.mel.bins)
        for b in 0..<cfg.mel.bins {
            var lo = nb, hi = 0
            for k in 0..<nb where filters[b * nb + k] != 0 {
                if k < lo { lo = k }
                hi = k + 1
            }
            binRanges[b] = lo < hi ? SIMD2<Int32>(Int32(lo), Int32(hi)) : .zero
        }
        melBinRange = device.makeBuffer(bytes: binRanges, length: binRanges.count * 8)!

        // Transpose depthwise/conv0 weights from [C][9] to [9][C] for coalesced GPU loads.
        let modelRef = model
        var convWeights: [Float] = []
        func appendTransposed(_ name: String, channels: Int) -> Int {
            let off = convWeights.count * 4
            let src = modelRef.floats(name)
            convWeights.reserveCapacity(convWeights.count + 9 * channels)
            for k in 0..<9 {
                for c in 0..<channels { convWeights.append(src[c * 9 + k]) }
            }
            return off
        }
        let subConv0WOff = appendTransposed("sub.conv0.w", channels: 256)
        let subDw1WOff = appendTransposed("sub.dw1.w", channels: 256)
        let subDw2WOff = appendTransposed("sub.dw2.w", channels: 256)
        let encDwWOffs = (0..<cfg.encoder.layers).map { appendTransposed("enc.\($0).conv.dw.w", channels: D) }
        convW = device.makeBuffer(bytes: convWeights, length: convWeights.count * 4)!
        sub0 = bp(max(maxT1 * 64 * 256 * 2, L * maxT3 * 2 * DD * 2))
        sub1 = bp(maxT2 * 32 * 256 * 2)
        sub1p = bp(maxT2 * 32 * 256 * 2)
        sub2 = bp(maxT3 * 16 * 256 * 2)
        sub2p = bp(maxT3 * 16 * 256 * 2)
        x = bp(maxT3 * D * 4)
        xn = bp(maxT3 * D * 2)
        h = bp(maxT3 * F * 2)
        qkv = bp((maxT3 + 32) * 3 * D * 2)  // attn_enc reads queries in blocks of 32
        ah = bp(maxT3 * D * 2)
        g = bp(maxT3 * D * 2)
        g2 = bp(maxT3 * D * 2)
        enc = bp(maxT3 * D * 2)
        crossKV = bp(L * maxT3 * 2 * DD * 2)
        let ckvW = b(L * 2 * DD * D * 2)
        let cknW = b(L * cfg.decoder.head_dim * 4)
        for i in 0..<L {
            memcpy(ckvW.contents().advanced(by: i * 2 * DD * D * 2),
                   model.buffer.contents().advanced(by: model.offset("dec.\(i).cross.kv.w")), 2 * DD * D * 2)
            memcpy(cknW.contents().advanced(by: i * cfg.decoder.head_dim * 4),
                   model.buffer.contents().advanced(by: model.offset("dec.\(i).cross.kn")), cfg.decoder.head_dim * 4)
        }
        crossKVW = ckvW
        crossKNW = cknW
        let R = Engine.maxRows
        xd = bp(R * DD * 4)
        dqkv = bp(R * (cfg.decoder.heads + 2 * cfg.decoder.kv_heads) * cfg.decoder.head_dim * 2)
        dah = bp(R * DD * 2)
        dq = bp(R * DD * 2)
        dh = bp(R * cfg.decoder.ffn * 2)
        logits = bp(cfg.decoder.vocab * 4)
        cacheK = bp(L * cfg.decoder.kv_heads * maxLen * cfg.decoder.head_dim * 2)
        cacheV = bp(L * cfg.decoder.kv_heads * maxLen * cfg.decoder.head_dim * 2)
        tokens = b(maxLen * 4)
        state = b(MemoryLayout<DecState>.stride)
        indirectArgs = b(16 * 12)

        func ropeTablePacked(_ positions: Int, _ headDim: Int, _ theta: Double) -> MTLBuffer {
            let half = headDim / 2
            var cs = [SIMD2<Float>](repeating: .zero, count: positions * half)
            for p in 0..<positions {
                for i in 0..<half {
                    let inv = 1.0 / pow(theta, Double(2 * i) / Double(headDim))
                    let a = Double(p) * Double(Float(inv))  // torch computes inv_freq in fp32
                    cs[p * half + i] = SIMD2<Float>(Float(cos(Double(Float(a)))), Float(sin(Double(Float(a)))))
                }
            }
            return device.makeBuffer(bytes: cs, length: cs.count * 8)!
        }
        encCosSin = ropeTablePacked(maxT3 + 8, D / cfg.encoder.heads, cfg.encoder.rope_theta)
        decCosSin = ropeTablePacked(maxLen + 8, cfg.decoder.head_dim, cfg.decoder.rope_theta)
        doneFlags = try (0..<DecodeQueue<MTLCommandBuffer>.maxInFlight).map { _ in
            guard let buf = device.makeBuffer(length: 16, options: .storageModeShared) else {
                throw EngineRuntimeError.bufferAllocationFailed
            }
            return buf
        }
        copyDone = try gpu.pipeline("copy_done")
        supportsBatchDecode = int4 == Set(Role.allCases) && rows.isEmpty
        let preferWideLongTiles = Engine.prefersWideLongWindowTiles(device)
        try warmPipelines(preferWideLongTiles: preferWideLongTiles)
        guard cfg.prompts.values.allSatisfy({ $0.values.allSatisfy { $0.count <= Engine.maxRows } }) else {
            throw EngineError.badModel("prompt longer than \(Engine.maxRows)")
        }
        encRefs = try resolveEncoder(
            subConv0W: subConv0WOff, subDw1W: subDw1WOff, subDw2W: subDw2WOff,
            encDwW: encDwWOffs, preferWideLongTiles: preferWideLongTiles
        )
        try quantizeDecoder(int4: int4, rows: rows)
    }

    private enum EngineRuntimeError: LocalizedError {
        case commandBufferUnavailable, commandEncoderUnavailable, commandBufferFailed, bufferAllocationFailed
        case invalidStepCostParameters
        case invalidBatchLayout
        case chunkOutOfBounds(samples: Int, maxBytes: Int)

        var errorDescription: String? {
            switch self {
            case .commandBufferUnavailable: "Could not create Metal command buffer"
            case .commandEncoderUnavailable: "Could not create Metal command encoder"
            case .commandBufferFailed: "Metal command buffer failed"
            case .bufferAllocationFailed: "Could not allocate Metal buffer"
            case .invalidStepCostParameters: "Invalid stepCost parameters"
            case .invalidBatchLayout: "The Metal decoder batch exceeds the available slots or score storage"
            case let .chunkOutOfBounds(samples, maxBytes):
                "Audio chunk (\(samples) samples) exceeds buffer limit (\(maxBytes) bytes)"
            }
        }
    }

    private func makeCommandBuffer() throws -> MTLCommandBuffer {
        guard let cb = gpu.queue.makeCommandBuffer() else { throw EngineRuntimeError.commandBufferUnavailable }
        return cb
    }

    private static func commandBufferError(_ cb: MTLCommandBuffer) -> Error? {
        cb.error ?? (cb.status == .error ? EngineRuntimeError.commandBufferFailed : nil)
    }

    private func makeCommandQueue() -> DecodeQueue<MTLCommandBuffer> {
        let flags = doneFlags
        return DecodeQueue(
            wait: { cb in
                cb.waitUntilCompleted()
                let gpuTime = cb.gpuEndTime > cb.gpuStartTime ? cb.gpuEndTime - cb.gpuStartTime : 0
                return (Self.commandBufferError(cb), gpuTime)
            },
            readDone: { slot in
                flags[slot].contents().load(as: Int32.self)
            }
        )
    }

    private func submitCommandBuffer(
        doneSource: (buffer: MTLBuffer, offset: Int)? = nil,
        doneSlot: Int? = nil,
        _ encode: (Pass) throws -> Void
    ) throws -> MTLCommandBuffer {
        try autoreleasepool {
            let cb = try makeCommandBuffer()
            let pass = try Pass(cb, profiler: profiler)
            defer { pass.end() }
            try encode(pass)
            if let doneSource, let doneSlot {
                let e = try pass.begin("copy_done")
                e.setComputePipelineState(copyDone)
                e.setBuffer(doneSource.buffer, offset: doneSource.offset, index: 0)
                e.setBuffer(doneFlags[doneSlot], offset: 0, index: 1)
                e.dispatchThreadgroups(
                    MTLSize(width: 1, height: 1, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: 1, height: 1, depth: 1)
                )
            }
            pass.end()
            cb.commit()
            return cb
        }
    }

    /// The decoder's matrices, by role. Each is stored as int8 (a scale per row) or 4-bit (a scale and offset per group
    /// of 32), chosen per role: `int4` lists the roles kept at 4 bits.
    public enum Role: String, CaseIterable { case qkv, selfO = "self-o", crossQ = "cross-q", crossO = "cross-o", gateUp = "gate-up", down, head }

    private struct BatchMat { let pipeline: MTLComputePipelineState; let perGroup, threads, tgBytes: Int }
    private struct BatchMatSet { let qkv, selfO, crossQ, crossO, gateUp, down, head: BatchMat; let headPairs: Int }
    private struct BatchCorePipelines { let batchInit, selfAttnOneBatch, crossAttnBatch, nextBatch: MTLComputePipelineState }

    private struct Mat {
        let q: Int, s: Int  // offsets of the packed weights and of the scales
        let pipeline: MTLComputePipelineState
        let perGroup: Int
        let threads: Int
        let tgBytes: Int
        let multiRow: MTLComputePipelineState  // one row per simdgroup, up to maxRows tokens
        let multiPerGroup: Int
        let multiThreads: Int
    }

    private struct DecoderRefs {
        struct Layer {
            let qkv, selfO, crossQ, crossO, gateUp, down: Mat
            let inputNorm, crossNorm, mlpNorm: Int  // offsets in the model buffer: the RMSNorm weights before qkv, cross.q, gate-up
            let qNorm, kNorm, crossQNorm: Int
            let cache: Int, crossKV: Int  // offsets in cacheK/cacheV and crossKV
        }
        let layers: [Layer]
        let head: Mat
        let embed, finalNorm: Int
        let prep, selfAttn, selfAttnOne, crossAttn, next, embedRow: MTLComputePipelineState
        let selfAttnThreads, crossAttnThreads, selfAttnOneThreads, selfAttnOneGroups: Int
    }

    // The field order and padding must match DecState and BatchDecState in Kernels.metal.
    struct DecState {
        var pos: Int32
        var done: Int32 = 0
        var promptLen: Int32
        var maxLen: Int32
        var eos: Int32
        var padding: (Int32, Int32, Int32) = (0, 0, 0)
    }

    struct BatchDecState {
        var activeCount: Int32
        var activeMask: Int32 = 0
        var allDone: Int32 = 0
        var maxLen: Int32
        var eos: Int32
        var padding: (Int32, Int32, Int32) = (0, 0, 0)
        var pos = SIMD8<Int32>()
        var done = SIMD8<Int32>(repeating: 1)
        var encLen = SIMD8<Int32>()
    }

    // Keep the extra caches only for the duration of the file transcription.
    private struct BatchBuffers {
        let slots, maxHeadPairs, audioSlotBytes, crossKVSlotBytes, cacheSlotBytes: Int
        let audio, crossKV, cacheK, cacheV, xd, logits, tokens, slotStates, batchState: MTLBuffer

        init?(engine: Engine, slots: Int, headPairs: Int) {
            let device = engine.device
            guard (Engine.minBatch...Engine.maxBatch).contains(slots),
                  engine.crossKV.length / 2 <= Int32.max, engine.cacheK.length / 2 <= Int32.max else { return nil }
            let hiddenBytes = engine.cfg.decoder.dim * MemoryLayout<Float>.stride
            let scoreBytes = headPairs * 8
            let bytesPerSlot = engine.audioBuf.length + engine.crossKV.length + 2 * engine.cacheK.length
                + engine.tokens.length + engine.state.length + hiddenBytes + scoreBytes
            let budget = device.recommendedMaxWorkingSetSize
            let projected = device.currentAllocatedSize + slots * bytesPerSlot + MemoryLayout<BatchDecState>.stride
            guard budget == 0 || UInt64(projected) <= budget else { return nil }

            // The batch encoder uses exactly the same strides and storage modes as the serial encoder.
            func repeated(_ buffer: MTLBuffer) -> MTLBuffer? {
                guard buffer.length <= device.maxBufferLength / slots else { return nil }
                return device.makeBuffer(length: slots * buffer.length, options: buffer.resourceOptions)
            }
            guard let audio = repeated(engine.audioBuf), let crossKV = repeated(engine.crossKV),
                  let cacheK = repeated(engine.cacheK), let cacheV = repeated(engine.cacheV),
                  let tokens = repeated(engine.tokens), let states = repeated(engine.state),
                  let xd = device.makeBuffer(length: slots * hiddenBytes, options: .storageModePrivate),
                  let logits = device.makeBuffer(length: slots * scoreBytes, options: .storageModePrivate),
                  let state = device.makeBuffer(length: MemoryLayout<BatchDecState>.stride, options: .storageModeShared)
            else { return nil }
            self.slots = slots
            maxHeadPairs = headPairs
            audioSlotBytes = engine.audioBuf.length
            crossKVSlotBytes = engine.crossKV.length
            cacheSlotBytes = engine.cacheK.length
            self.audio = audio
            self.crossKV = crossKV
            self.cacheK = cacheK
            self.cacheV = cacheV
            self.xd = xd
            self.logits = logits
            self.tokens = tokens
            slotStates = states
            batchState = state
        }
    }

    private static func roleSpec(_ role: Role) -> (epi: Epi, norm: Bool) {
        switch role {
        case .qkv, .crossQ: (.store, true)
        case .selfO, .crossO, .down: (.residual, false)
        case .gateUp: (.swiglu, true)
        case .head: (.argmax, true)
        }
    }

    private static func q4Choice(_ role: Role, batched: Bool = false) -> (lanes: Int, r: Int, threads: Int) {
        switch role {
        case .qkv:    (8, 1, 128)
        case .selfO:  (32, 1, batched ? 256 : 64)
        case .crossO: (16, 1, batched ? 128 : 256)
        case .crossQ, .gateUp, .down: (32, 1, 256)
        case .head:   (32, 2, 256)
        }
    }

    private typealias BatchPipelines = (core: BatchCorePipelines, mats: BatchMatSet)

    private func resolveBatchPipelines(batch: Int) -> BatchPipelines? {
        guard supportsBatchDecode, (Self.minBatch...Self.maxBatch).contains(batch),
              let core = batchCore, let mats = batch <= 4 ? batch4Mats : batch8Mats else { return nil }
        return (core, mats)
    }

    private func makeBatchCore() -> BatchCorePipelines? {
        guard let start = try? gpu.pipeline("dec_batch_init"),
              let selfAttention = try? gpu.pipeline("dec_self_attn_one_batch"),
              let crossAttention = try? gpu.pipeline("dec_cross_attn_batch"),
              let next = try? gpu.pipeline("dec_next_batch"),
              [start, selfAttention, crossAttention, next].allSatisfy({ $0.threadExecutionWidth == 32 }),
              start.maxTotalThreadsPerThreadgroup >= 32,
              selfAttention.maxTotalThreadsPerThreadgroup >= dec.selfAttnOneThreads,
              crossAttention.maxTotalThreadsPerThreadgroup >= dec.crossAttnThreads,
              next.maxTotalThreadsPerThreadgroup >= 256 else { return nil }
        return BatchCorePipelines(batchInit: start, selfAttnOneBatch: selfAttention,
                                  crossAttnBatch: crossAttention, nextBatch: next)
    }

    private func makeBatchMatSet(nv: Int) -> BatchMatSet? {
        let dc = cfg.decoder
        func makeMat(_ role: Role, K: Int) throws -> BatchMat? {
            let (epi, norm) = Self.roleSpec(role), bc = Self.q4Choice(role, batched: true)
            let bName = bc.lanes == 32 ? "gemv_q4_batch\(nv)_r\(bc.r)" : "gemv_q4_batch\(nv)_l\(bc.lanes)_r\(bc.r)"
            let bPipe = try gpu.pipeline(bName, ints: [0: epi.rawValue, 7: Int32(K / 32)], bools: [4: norm, 6: role == .head])
            // The normalized path caches one tile, 32 group sums and up to eight SIMD partials per lane.
            let scratch = norm ? nv * (16 * 33 + 32 + 8) * 4 : 16
            guard bPipe.threadExecutionWidth == 32, bc.threads <= min(256, bPipe.maxTotalThreadsPerThreadgroup),
                  scratch + bPipe.staticThreadgroupMemoryLength <= gpu.device.maxThreadgroupMemoryLength else { return nil }
            return BatchMat(pipeline: bPipe, perGroup: bc.threads / bc.lanes * bc.r, threads: bc.threads, tgBytes: scratch)
        }

        do {
            guard let qkv = try makeMat(.qkv, K: dc.dim), let selfO = try makeMat(.selfO, K: dc.dim),
                  let crossQ = try makeMat(.crossQ, K: dc.dim), let crossO = try makeMat(.crossO, K: dc.dim),
                  let gateUp = try makeMat(.gateUp, K: dc.dim), let down = try makeMat(.down, K: dc.ffn),
                  let head = try makeMat(.head, K: dc.dim)
            else { return nil }
            let headPairs = (dc.vocab + head.perGroup - 1) / head.perGroup
            return BatchMatSet(qkv: qkv, selfO: selfO, crossQ: crossQ, crossO: crossO,
                               gateUp: gateUp, down: down, head: head, headPairs: headPairs)
        } catch {
            return nil
        }
    }

    private func prepareBatchExecution(activeCount: Int) -> BatchBuffers? {
        guard supportsBatchDecode, activeCount >= Engine.minBatch else { return nil }
        let desired = min(Engine.maxBatch, activeCount)
        for slots in (desired > 4 ? [desired, 4] : [desired]) {
            guard let pipelines = resolveBatchPipelines(batch: slots) else { continue }
            if let buffers = BatchBuffers(engine: self, slots: slots, headPairs: pipelines.mats.headPairs) {
                return buffers
            }
        }
        return nil
    }

    /// Makes the quantised copies of the decoder's matrices on the GPU. The tied embedding gets a copy for the output
    /// head; the fp16 original stays for looking up token embeddings.
    private func quantizeDecoder(int4: Set<Role>, rows rowChoice: [Role: Int]) throws {
        let dc = cfg.decoder
        let names: [(Role, String)] = [(.qkv, "self.qkv.w"), (.selfO, "self.o.w"), (.crossQ, "cross.q.w"), (.crossO, "cross.o.w"),
                                       (.gateUp, "mlp.gu.w"), (.down, "mlp.down.w")]
        var specs: [(role: Role, name: String)] = [(.head, "dec.embed")]
        for i in 0..<dc.layers { specs += names.map { ($0.0, "dec.\(i).\($0.1)") } }

        struct QuantJob { let role: Role; let name: String; let rows, K, q, s, srcOffset: Int }
        var jobs: [QuantJob] = []
        jobs.reserveCapacity(specs.count)
        var at: [String: QuantJob] = [:]
        var size = 0
        for spec in specs {
            guard let entry = model.entries[spec.name], entry.shape.count == 2 else {
                throw EngineError.badModel("missing tensor \(spec.name)")
            }
            let rows = entry.shape[0], K = entry.shape[1]
            let four = int4.contains(spec.role)
            let q = size, sc = q + (four ? rows * K / 2 : rows * K)
            size = (sc + (four ? rows * K / 32 * 4 : rows * 4) + 255) / 256 * 256
            let job = QuantJob(role: spec.role, name: spec.name, rows: rows, K: K, q: q, s: sc, srcOffset: entry.offset)
            jobs.append(job)
            at[spec.name] = job
        }
        guard let buffer = gpu.device.makeBuffer(length: max(size, 16), options: .storageModePrivate) else {
            throw EngineRuntimeError.bufferAllocationFailed
        }
        let q8Pipe = try gpu.pipeline("quantize_rows"), q4Pipe = try gpu.pipeline("quantize_rows_q4")
        let cb = try makeCommandBuffer()
        guard let e = cb.makeComputeCommandEncoder(dispatchType: .concurrent) else {
            throw EngineRuntimeError.commandEncoderUnavailable
        }
        for job in jobs {
            var K = Int32(job.K)
            e.setBuffer(model.buffer, offset: job.srcOffset, index: 0)
            e.setBuffer(buffer, offset: job.q, index: 1)
            e.setBuffer(buffer, offset: job.s, index: 2)
            e.setBytes(&K, length: 4, index: 3)
            if int4.contains(job.role) {
                e.setComputePipelineState(q4Pipe)
                e.dispatchThreads(MTLSize(width: job.K / 32, height: job.rows, depth: 1), threadsPerThreadgroup: MTLSize(width: 32, height: 8, depth: 1))
            } else {
                e.setComputePipelineState(q8Pipe)
                e.dispatchThreadgroups(MTLSize(width: job.rows, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
            }
        }
        e.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()
        if let error = Self.commandBufferError(cb) { throw error }
        packed = buffer

        func mat(_ name: String, _ role: Role) throws -> Mat {
            let (epi, norm) = Self.roleSpec(role)
            guard let job = at[name] else { throw EngineError.badModel("missing tensor \(name)") }
            let four = int4.contains(role)
            if four {
                let choice = Self.q4Choice(role)
                let r = rowChoice[role] ?? choice.r
                let lanes = rowChoice[role] != nil ? 32 : choice.lanes
                let threads = rowChoice[role] != nil ? 256 : choice.threads
                let K = job.K
                let kName = lanes == 32 ? "gemv_q4_r\(r)" : "gemv_q4_l\(lanes)_r\(r)"
                let pipeline = try gpu.pipeline(kName, ints: [0: epi.rawValue, 7: Int32(K / 32)], bools: [2: true, 4: norm, 5: norm, 6: role == .head])
                let multiRow = try gpu.pipeline("gemv_q4_r1_rows", ints: [0: epi.rawValue, 7: Int32(K / 32)], bools: [2: true, 4: norm, 5: false, 6: false])
                let tgBytes = norm ? (16 * (K / 32 + 1) + K / 32 + 8) * 4 : 16
                let perGroup = (threads / 32) * (32 / lanes) * r
                return Mat(q: job.q, s: job.s, pipeline: pipeline, perGroup: perGroup, threads: threads, tgBytes: tgBytes,
                           multiRow: multiRow, multiPerGroup: 8, multiThreads: 256)
            } else {
                let r = rowChoice[role] ?? (role == .gateUp ? 2 : 4)
                let pipeline = try gpu.pipeline("gemv_q8_r\(r)", ints: [0: epi.rawValue], bools: [2: true, 4: norm, 6: role == .head])
                let multiRow = try gpu.pipeline("gemv_q8_r1_rows", ints: [0: epi.rawValue], bools: [2: true, 4: norm, 6: false])
                return Mat(q: job.q, s: job.s, pipeline: pipeline, perGroup: 8 * r, threads: 256, tgBytes: 16,
                           multiRow: multiRow, multiPerGroup: 8, multiThreads: 256)
            }
        }
        let cacheStride = dc.kv_heads * maxLen * dc.head_dim * 2
        dec = DecoderRefs(
            layers: try (0..<dc.layers).map { i in
                let o = "dec.\(i)."
                return .init(qkv: try mat(o + "self.qkv.w", .qkv), selfO: try mat(o + "self.o.w", .selfO),
                             crossQ: try mat(o + "cross.q.w", .crossQ), crossO: try mat(o + "cross.o.w", .crossO),
                             gateUp: try mat(o + "mlp.gu.w", .gateUp), down: try mat(o + "mlp.down.w", .down),
                             inputNorm: model.offset(o + "input_layernorm"), crossNorm: model.offset(o + "post_attention_layernorm"),
                             mlpNorm: model.offset(o + "final_layernorm"),
                             qNorm: model.offset(o + "self.qn"), kNorm: model.offset(o + "self.kn"), crossQNorm: model.offset(o + "cross.qn"),
                             cache: i * cacheStride, crossKV: i * maxT3 * 2 * dc.dim * 2)
            },
            head: try mat("dec.embed", .head), embed: model.offset("dec.embed"), finalNorm: model.offset("dec.norm"),
            prep: try gpu.pipeline("dec_prep"), selfAttn: try gpu.pipeline("dec_self_attn"),
            selfAttnOne: try gpu.pipeline("dec_self_attn_one"), crossAttn: try gpu.pipeline("dec_cross_attn"),
            next: try gpu.pipeline("dec_next"), embedRow: try gpu.pipeline("dec_embed"),
            selfAttnThreads: 128, crossAttnThreads: 256,
            selfAttnOneThreads: 256, selfAttnOneGroups: dc.heads)
    }

    private enum GemmOp {
        case single(MTLComputePipelineState, tm: Int, tn: Int, sgs: Int)
        case splitK(split: MTLComputePipelineState, reduce: MTLComputePipelineState, tm: Int, tn: Int, sgs: Int, sk: Int)
    }

    private struct GemmMat {
        let wBuf: MTLBuffer, w: Int, b: Int
        let opXS, opS, opM, opL, opXL: GemmOp

        func pick(_ M: Int) -> GemmOp {
            if M <= 50 { return opXS }
            if M <= 110 { return opS }
            if M <= 190 { return opM }
            if M <= 2000 { return opL }
            return opXL
        }
    }

    private struct EncoderRefs {
        struct Layer {
            let normFF1, normSelfAtt, normConv, normFF2: Int
            let ff1Gu, ff1Down, attnQkv, attnO, convPw1, convPw2, ff2Gu, ff2Down: GemmMat
            let attnQn, attnKn, convDwW, convDwB: Int
        }
        let melFrames, melStats, subConv0, subDw, rmsnorm, qkNormRope96, attnEnc, dwconvSilu, crossKVNormTranspose: MTLComputePipelineState
        let melFilters, melWindow: Int
        let subConv0W, subConv0B, subDw1W, subDw1B, subDw2W, subDw2B: Int
        let subPw1, subPw2, subOut: GemmMat
        let encOutNorm: Int
        let layers: [Layer]
        let crossKV: GemmMat
    }

    private func resolveEncoder(
        subConv0W: Int, subDw1W: Int, subDw2W: Int, encDwW: [Int], preferWideLongTiles: Bool
    ) throws -> EncoderRefs {
        let c = cfg.encoder, D = c.dim, F = c.ffn, dc = cfg.decoder, DD = dc.dim
        func gmat(_ wt: String?, wBuf: MTLBuffer? = nil, _ bias: String?, N: Int, K: Int, epi: Epi) throws -> GemmMat {
            let paired = epi == .swiglu || epi == .glu
            let hasBias = bias != nil
            func makeOp(_ M: Int) throws -> GemmOp {
                if let sk = Engine.gemmSplitK(M: M, N: N, K: K, epi: epi) {
                    let pSplit = try gpu.pipeline("gemm_splitk\(sk.sk)_\(sk.tm)x\(sk.tn)_\(sk.sgs)", ints: [0: epi.rawValue], bools: [1: hasBias])
                    let pRed = try gpu.pipeline("gemm_splitk\(sk.sk)_reduce", ints: [0: epi.rawValue], bools: [1: hasBias])
                    return .splitK(split: pSplit, reduce: pRed, tm: sk.tm, tn: sk.tn, sgs: sk.sgs, sk: sk.sk)
                }
                let t = Engine.gemmTile(M: M, N: N, K: K, paired: paired, preferWideLongTiles: preferWideLongTiles)
                let p = try gpu.pipeline("gemm_\(t.0)x\(t.1)_\(t.2)", ints: [0: epi.rawValue], bools: [1: hasBias])
                return .single(p, tm: t.0, tn: t.1, sgs: t.2)
            }
            return GemmMat(wBuf: wBuf ?? model.buffer, w: wt.map { model.offset($0) } ?? 0,
                           b: bias.map { model.offset($0) } ?? 0,
                           opXS: try makeOp(38), opS: try makeOp(75), opM: try makeOp(138), opL: try makeOp(400), opXL: try makeOp(4600))
        }
        let layers = try (0..<c.layers).map { i in
            let o = "enc.\(i)."
            return EncoderRefs.Layer(
                normFF1: model.offset(o + "norm_feed_forward1"),
                normSelfAtt: model.offset(o + "norm_self_att"),
                normConv: model.offset(o + "norm_conv"),
                normFF2: model.offset(o + "norm_feed_forward2"),
                ff1Gu: try gmat(o + "ff1.gu.w", o + "ff1.gu.b", N: F, K: D, epi: .swiglu),
                ff1Down: try gmat(o + "ff1.down.w", o + "ff1.down.b", N: D, K: F, epi: .residual),
                attnQkv: try gmat(o + "attn.qkv.w", nil, N: 3 * D, K: D, epi: .store),
                attnO: try gmat(o + "attn.o.w", o + "attn.o.b", N: D, K: D, epi: .residual),
                convPw1: try gmat(o + "conv.pw1.w", o + "conv.pw1.b", N: D, K: D, epi: .glu),
                convPw2: try gmat(o + "conv.pw2.w", o + "conv.pw2.b", N: D, K: D, epi: .residual),
                ff2Gu: try gmat(o + "ff2.gu.w", o + "ff2.gu.b", N: F, K: D, epi: .swiglu),
                ff2Down: try gmat(o + "ff2.down.w", o + "ff2.down.b", N: D, K: F, epi: .residual),
                attnQn: model.offset(o + "attn.qn"),
                attnKn: model.offset(o + "attn.kn"),
                convDwW: encDwW[i],
                convDwB: model.offset(o + "conv.dw.b"))
        }
        return EncoderRefs(
            melFrames: try gpu.pipeline("mel_frames"),
            melStats: try gpu.pipeline("mel_stats"),
            subConv0: try gpu.pipeline("sub_conv0"),
            subDw: try gpu.pipeline("sub_dw"),
            rmsnorm: try gpu.pipeline("rmsnorm_rows"),
            qkNormRope96: try gpu.pipeline("qk_norm_rope96"),
            attnEnc: try gpu.pipeline("attn_enc"),
            dwconvSilu: try gpu.pipeline("dwconv_silu"),
            crossKVNormTranspose: try gpu.pipeline("cross_kv_norm_transpose"),
            melFilters: model.offset("mel.filters"),
            melWindow: model.offset("mel.window"),
            subConv0W: subConv0W,
            subConv0B: model.offset("sub.conv0.b"),
            subDw1W: subDw1W,
            subDw1B: model.offset("sub.dw1.b"),
            subDw2W: subDw2W,
            subDw2B: model.offset("sub.dw2.b"),
            subPw1: try gmat("sub.pw1.w", "sub.pw1.b", N: 256, K: 256, epi: .silu),
            subPw2: try gmat("sub.pw2.w", "sub.pw2.b", N: 256, K: 256, epi: .silu),
            subOut: try gmat("sub.out.w", "sub.out.b", N: D, K: 4096, epi: .float),
            encOutNorm: model.offset("enc.out_norm"),
            layers: layers,
            crossKV: try gmat(nil, wBuf: crossKVW, nil, N: dc.layers * 2 * DD, K: D, epi: .store))
    }

    /// Transcribes 16 kHz mono samples in [-1, 1). Pass `language` (ISO 639-1 code such as `"en"`, `"fr"`, `"es"`, or `"auto"`) or `nil` for auto-detect.
    public func transcribe(_ audio: [Float], mode: Mode = .clean, language: String? = nil) throws -> (text: String, timing: Timing) {
        try Task.checkCancellation()
        let resolvedLanguage = language ?? (cfg.prompts["auto"] != nil ? "auto" : "en")
        let limit = Int((cfg.mel.max_clip_s - cfg.mel.overlap_s) * 16000)
        let chunks = audio.count <= limit ? [audio[...]] : Engine.split(audio, config: cfg.mel)
        if chunks.count == 1 {
            return try transcribeGuarded(chunks[0], mode: mode, language: resolvedLanguage, depth: 0)
        }

        let active = try chunks.filter { chunk in
            try Task.checkCancellation()
            return isActiveChunk(chunk)
        }
        guard !active.isEmpty else { return ("", Timing()) }
        let prompt = try resolvePrompt(mode: mode, language: resolvedLanguage)
        return try autoreleasepool {
            var timing = Timing()
            var texts: [String] = []
            let buffers = prepareBatchExecution(activeCount: active.count)
            var remaining = active[...]
            while !remaining.isEmpty {
                try Task.checkCancellation()
                let count = min(remaining.count, buffers?.slots ?? 1)
                let group = remaining.prefix(count)
                remaining = remaining.dropFirst(count)
                guard let buffers, let pipelines = resolveBatchPipelines(batch: count),
                      pipelines.mats.headPairs <= buffers.maxHeadPairs else {
                    for chunk in group {
                        let (text, t) = try transcribeActiveChunk(chunk, mode: mode, language: resolvedLanguage, depth: 0)
                        timing.add(t)
                        if !text.isEmpty { texts.append(text) }
                    }
                    continue
                }

                let (results, t) = try transcribeBatch(group, prompt: prompt, bufs: buffers, pipelines: pipelines)
                timing.add(t)
                for (chunk, result) in zip(group, results) {
                    if needsRecovery(chunk, text: result.text, hitCap: result.hitCap, depth: 0) {
                        let (text, recovery) = try recover(chunk, mode: mode, language: resolvedLanguage, depth: 0, spent: Timing())
                        timing.add(recovery)
                        if !text.isEmpty { texts.append(text) }
                    } else {
                        timing.tokens += result.tokens
                        if !result.text.isEmpty { texts.append(result.text) }
                    }
                }
            }
            return (texts.joined(separator: Engine.separator(resolvedLanguage)), timing)
        }
    }

    /// Runs the model once on a second of silence and drops the text. `transcribe` skips silence, so this is the way
    /// to keep the GPU's clocks up: call it every 200 ms or so while someone is speaking, and the real transcription is
    /// fast when they stop.
    public func keepWarm() throws {
        let warmLang = cfg.prompts["en"] != nil ? "en" : (cfg.prompts.keys.first ?? "en")
        _ = try transcribeChunk(Engine.oneSecondOfSilence[...], mode: .clean, language: warmLang)
    }

    private static let oneSecondOfSilence = [Float](repeating: 0, count: 16000)

    static func separator(_ language: String) -> String { language == "zh" || language == "ja" ? "" : " " }

    static let silencePeakThreshold: Float = 1e-3  // -60 dBFS
    private static let minRecoverySplitSamples = 4 * 16000
    private static let maxRecoveryDepth = 2

    static func peakAmplitude(_ samples: ArraySlice<Float>) -> Float {
        guard !samples.isEmpty else { return 0 }
        var peak: Float = 0
        samples.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            vDSP_maxmgv(base, 1, &peak, vDSP_Length(buf.count))
        }
        return peak
    }

    public static func hasLoop(_ text: String) -> Bool {
        let words = text.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "'" }).map(String.init)
        guard words.count >= 10 else { return false }
        for span in 1...4 where words.count >= span * 5 {
            var run = 1
            var i = span
            while i + span <= words.count {
                if words[i..<(i + span)] == words[(i - span)..<i] {
                    run += 1
                    if run >= 5 { return true }
                    i += span
                } else {
                    run = 1
                    i += 1
                }
            }
        }
        for span in 2...min(8, words.count / 3) {
            var counts: [String: Int] = [:]
            var maxCount = 0
            for i in 0...(words.count - span) {
                let key = words[i..<(i + span)].joined(separator: " ")
                let c = (counts[key] ?? 0) + 1
                counts[key] = c
                if c > maxCount { maxCount = c }
            }
            if maxCount >= 4 && maxCount * span * 2 >= words.count { return true }
        }
        return false
    }

    static func quietMidpoint(_ chunk: ArraySlice<Float>, win: Int) -> Int {
        let base = chunk.startIndex, count = chunk.count
        let mid = base + count / 2
        let halfSearch = min(count / 4, 2 * 16000)
        let start = max(base + count / 4, mid - halfSearch)
        let end = min(base + count - count / 4, mid + halfSearch)
        guard end - start > win else { return mid }
        var best = Float.infinity, split = mid
        var i = start
        while i + win <= end {
            var e: Float = 0
            for j in 0..<win { let v = chunk[i + j]; e += v * v }
            if e < best { best = e; split = i + win / 2 }
            i += win
        }
        return split
    }

    private func isActiveChunk(_ chunk: ArraySlice<Float>) -> Bool {
        chunk.count / cfg.mel.hop >= 2 && Self.peakAmplitude(chunk) >= Self.silencePeakThreshold
    }

    private func transcribeGuarded(_ chunk: ArraySlice<Float>, mode: Mode, language: String, depth: Int) throws -> (String, Timing) {
        guard isActiveChunk(chunk) else { return ("", Timing()) }
        return try transcribeActiveChunk(chunk, mode: mode, language: language, depth: depth)
    }

    private func transcribeActiveChunk(_ chunk: ArraySlice<Float>, mode: Mode, language: String, depth: Int) throws -> (String, Timing) {
        let (text, t, hitCap) = try transcribeChunk(chunk, mode: mode, language: language)
        if needsRecovery(chunk, text: text, hitCap: hitCap, depth: depth) {
            return try recover(chunk, mode: mode, language: language, depth: depth, spent: t)
        }
        return (text, t)
    }

    private func needsRecovery(_ chunk: ArraySlice<Float>, text: String, hitCap: Bool, depth: Int) -> Bool {
        (hitCap || (!text.isEmpty && Self.hasLoop(text))) && depth < Self.maxRecoveryDepth
            && chunk.count >= 2 * Self.minRecoverySplitSamples
    }

    private func recover(_ chunk: ArraySlice<Float>, mode: Mode, language: String, depth: Int, spent: Timing) throws -> (String, Timing) {
        try Task.checkCancellation()
        let cut = Self.quietMidpoint(chunk, win: cfg.mel.min_energy_window)
        let (leftText, leftT) = try transcribeGuarded(chunk[chunk.startIndex..<cut], mode: mode, language: language, depth: depth + 1)
        try Task.checkCancellation()
        let (rightText, rightT) = try transcribeGuarded(chunk[cut..<chunk.endIndex], mode: mode, language: language, depth: depth + 1)
        var total = spent
        total.add(leftT)
        total.add(rightT)
        total.tokens = leftT.tokens + rightT.tokens
        let combined = [leftText, rightText].filter { !$0.isEmpty }.joined(separator: Engine.separator(language))
        return (combined, total)
    }

    /// Splits long audio at its quietest point near each 35 s boundary, as Cohere's feature extractor does.
    static func split(_ audio: [Float], config c: Model.Config.Mel) -> [ArraySlice<Float>] {
        let chunk = Int((c.max_clip_s * 16000).rounded()), context = Int((c.overlap_s * 16000).rounded())
        let win = c.min_energy_window
        var out: [ArraySlice<Float>] = []
        var idx = 0
        while idx < audio.count {
            if idx + chunk >= audio.count { out.append(audio[idx...]); break }
            let start = max(idx, idx + chunk - context), end = min(idx + chunk, audio.count)
            var split = idx + chunk
            if end > start {
                if end - start <= win {
                    split = (start + end) / 2
                } else {
                    var best = Float.infinity
                    split = start
                    var i = 0
                    while i < end - start - win {
                        var e: Float = 0
                        for j in 0..<win { let v = audio[start + i + j]; e += v * v }
                        e = (e / Float(win)).squareRoot()
                        if e < best { best = e; split = start + i }
                        i += win
                    }
                }
            }
            split = max(idx + 1, min(split, audio.count))
            out.append(audio[idx..<split])
            idx = split
        }
        return out
    }

    private struct ChunkDims {
        let samples, T, T1, T2, T3: Int
    }

    private struct ChunkResult {
        let text: String
        let tokens: Int
        let hitCap: Bool
    }

    private func resolvePrompt(mode: Mode, language: String) throws -> [Int] {
        guard let prompt = cfg.prompts[language]?[mode.rawValue] ?? cfg.prompts["en"]?[mode.rawValue] else {
            let supported = cfg.prompts.keys.sorted().joined(separator: ", ")
            throw EngineError.badModel("unsupported language '\(language)' (exported: \(supported))")
        }
        return prompt
    }

    private func chunkDims(for audio: ArraySlice<Float>, maxBytes: Int) throws -> ChunkDims? {
        let T = audio.count / cfg.mel.hop  // the frames the extractor keeps
        guard T >= 2 else { return nil }
        let T1 = (T - 1) / 2 + 1
        let T2 = (T1 - 1) / 2 + 1
        let T3 = (T2 - 1) / 2 + 1
        let (byteCount, overflow) = audio.count.multipliedReportingOverflow(by: MemoryLayout<Float>.stride)
        guard !overflow, byteCount <= maxBytes, T <= maxFrames, T1 <= maxT1, T2 <= maxT2, T3 <= maxT3 else {
            throw EngineRuntimeError.chunkOutOfBounds(samples: audio.count, maxBytes: maxBytes)
        }
        return ChunkDims(samples: audio.count, T: T, T1: T1, T2: T2, T3: T3)
    }

    private func copyAudio(_ audio: ArraySlice<Float>, to buffer: MTLBuffer, offset: Int, capacity: Int) throws {
        let (byteCount, overflow) = audio.count.multipliedReportingOverflow(by: MemoryLayout<Float>.stride)
        guard !overflow, byteCount > 0, offset >= 0, byteCount <= capacity, offset + byteCount <= buffer.length else {
            throw EngineRuntimeError.chunkOutOfBounds(samples: audio.count, maxBytes: capacity)
        }
        try audio.withUnsafeBytes { raw in
            guard let base = raw.baseAddress, raw.count == byteCount else {
                throw EngineRuntimeError.chunkOutOfBounds(samples: audio.count, maxBytes: capacity)
            }
            memcpy(buffer.contents().advanced(by: offset), base, byteCount)
        }
    }

    private func initSlotState(tokens: UnsafeMutablePointer<Int32>, state: UnsafeMutableRawPointer, prompt: [Int]) {
        for (i, id) in prompt.enumerated() { tokens[i] = Int32(id) }
        let initial = DecState(pos: Int32(prompt.count - 1), promptLen: Int32(prompt.count),
                               maxLen: Int32(maxLen), eos: Int32(cfg.eos))
        state.storeBytes(of: initial, as: DecState.self)
    }

    private func decodeSlotResult(
        tokens tok: UnsafePointer<Int32>, pos: Int32, done: Int32, promptCount: Int
    ) -> ChunkResult {
        let maxSteps = max(0, maxLen - promptCount)
        let rawEnd = done != 0 ? Int(pos) + 2 : Int(pos) + 1
        let clampedEnd = max(promptCount, min(rawEnd, maxLen))
        let ids = (promptCount..<clampedEnd).map { Int(tok[$0]) }
        let hitCap = done == 0 || (ids.count >= maxSteps && ids.last != cfg.eos)
        return ChunkResult(text: detok.decode(ids), tokens: ids.count, hitCap: hitCap)
    }

    // Reuse the serial prompt pass for each chunk, then share weight reads across active lanes.
    private func transcribeBatch(
        _ chunks: ArraySlice<ArraySlice<Float>>, prompt: [Int], bufs: BatchBuffers,
        pipelines: BatchPipelines
    ) throws -> ([ChunkResult], Timing) {
        let B = chunks.count
        guard B >= Engine.minBatch, B <= bufs.slots, B <= Engine.maxBatch, pipelines.mats.headPairs <= bufs.maxHeadPairs else {
            throw EngineRuntimeError.invalidBatchLayout
        }
        var timing = Timing()

        let t0 = ProcessInfo.processInfo.systemUptime
        var dims: [ChunkDims] = []
        dims.reserveCapacity(B)
        for (s, chunk) in chunks.enumerated() {
            try Task.checkCancellation()
            guard let d = try chunkDims(for: chunk, maxBytes: bufs.audioSlotBytes) else {
                throw EngineRuntimeError.chunkOutOfBounds(samples: chunk.count, maxBytes: bufs.audioSlotBytes)
            }
            try copyAudio(chunk, to: bufs.audio, offset: s * bufs.audioSlotBytes, capacity: bufs.audioSlotBytes)
            dims.append(d)
        }
        timing.mel = max(0, ProcessInfo.processInfo.systemUptime - t0)

        let tokBase = bufs.tokens.contents().assumingMemoryBound(to: Int32.self)
        let slotStBase = bufs.slotStates.contents()
        let stateStride = MemoryLayout<DecState>.stride
        for s in 0..<B {
            initSlotState(tokens: tokBase.advanced(by: s * maxLen), state: slotStBase.advanced(by: s * stateStride), prompt: prompt)
        }

        var initial = BatchDecState(activeCount: Int32(B), maxLen: Int32(maxLen), eos: Int32(cfg.eos))
        for s in 0..<B { initial.encLen[s] = Int32(dims[s].T3) }
        bufs.batchState.contents().storeBytes(of: initial, as: BatchDecState.self)

        let maxSteps = maxLen - prompt.count
        let maxBatchSteps = max(0, maxSteps - 1)
        initBatchIndirectArgs(mats: pipelines.mats, batch: B, idle: maxBatchSteps == 0)

        let t1 = ProcessInfo.processInfo.systemUptime
        var queue = makeCommandQueue()
        defer { queue.drain() }

        let batchDoneSource = (buffer: bufs.batchState, offset: Self.batchDoneByteOffset)
        for s in 0..<B {
            let d = dims[s]
            let isLast = s == B - 1
            try queue.submitEncoder(trackDone: isLast && maxBatchSteps > 0) { doneSlot in
                let encStart = ProcessInfo.processInfo.systemUptime
                let cb = try submitCommandBuffer(
                    doneSource: doneSlot != nil ? batchDoneSource : nil,
                    doneSlot: doneSlot
                ) { pass in
                    try encodeEncoder(
                        pass,
                        audioBuffer: bufs.audio, audioOffset: s * bufs.audioSlotBytes,
                        crossKVBuffer: bufs.crossKV, crossKVOffset: s * bufs.crossKVSlotBytes,
                        samples: d.samples, T: d.T, T1: d.T1, T2: d.T2, T3: d.T3
                    )
                    try encodeEmbedding(
                        pass,
                        tokensBuffer: bufs.tokens, tokensOffset: s * maxLen * 4,
                        stateBuffer: bufs.slotStates, stateOffset: s * stateStride,
                        rows: prompt.count
                    )
                    let slotTarget = SingleDecodeTarget(
                        tokens: (bufs.tokens, s * maxLen * 4),
                        state: (bufs.slotStates, s * stateStride),
                        cacheK: (bufs.cacheK, s * bufs.cacheSlotBytes),
                        cacheV: (bufs.cacheV, s * bufs.cacheSlotBytes),
                        crossKV: (bufs.crossKV, s * bufs.crossKVSlotBytes),
                        nextXD: (bufs.xd, s * cfg.decoder.dim * 4),
                        numIndirect: 0
                    )
                    try encodeSteps(pass, count: 1, S: d.T3, firstRows: prompt.count, target: slotTarget)
                    if isLast {
                        let e = try pass.begin("dec_batch_init")
                        e.setComputePipelineState(pipelines.core.batchInit)
                        e.setBuffer(bufs.slotStates, offset: 0, index: 0)
                        e.setBuffer(bufs.batchState, offset: 0, index: 1)
                        e.setBuffer(indirectArgs, offset: 0, index: 2)
                        var numIndirect = Int32(10)
                        e.setBytes(&numIndirect, length: 4, index: 3)
                        e.dispatchThreadgroups(
                            MTLSize(width: 1, height: 1, depth: 1),
                            threadsPerThreadgroup: MTLSize(width: 32, height: 1, depth: 1)
                        )
                    }
                }
                timing.cpuEncode += max(0, ProcessInfo.processInfo.systemUptime - encStart)
                return cb
            }
        }

        let encodedSteps = try queue.runDecode(maxSteps: maxBatchSteps) { _, count, slot in
            try submitCommandBuffer(doneSource: batchDoneSource, doneSlot: slot) { pass in
                try encodeBatchSteps(pass, bufs: bufs, pipelines: pipelines, batch: B, count: count)
            }
        }
        if let error = queue.drain() { throw error }
        try Task.checkCancellation()

        let wallGpu = max(0, ProcessInfo.processInfo.systemUptime - t1)
        timing.encoder = min(queue.encoderGpuTime, wallGpu)
        timing.decoder = max(0, wallGpu - timing.encoder)
        timing.steps = B + encodedSteps

        let state = bufs.batchState.contents().load(as: BatchDecState.self)
        var results: [ChunkResult] = []
        results.reserveCapacity(B)
        for s in 0..<B {
            let res = decodeSlotResult(
                tokens: tokBase.advanced(by: s * maxLen), pos: state.pos[s], done: state.done[s], promptCount: prompt.count
            )
            results.append(res)
        }
        return (results, timing)
    }

    private func transcribeChunk(_ audio: ArraySlice<Float>, mode: Mode, language: String) throws -> (String, Timing, Bool) {
        try Task.checkCancellation()
        var timing = Timing()
        let t0 = ProcessInfo.processInfo.systemUptime
        guard let dims = try chunkDims(for: audio, maxBytes: audioBuf.length) else { return ("", timing, false) }
        try copyAudio(audio, to: audioBuf, offset: 0, capacity: audioBuf.length)
        timing.mel = max(0, ProcessInfo.processInfo.systemUptime - t0)  // the copy; the features themselves are made on the GPU

        let prompt = try resolvePrompt(mode: mode, language: language)
        let tok = tokens.contents().assumingMemoryBound(to: Int32.self)
        initSlotState(tokens: tok, state: state.contents(), prompt: prompt)

        let maxSteps = maxLen - prompt.count
        initIndirectArgs(idle: false)

        let t1 = ProcessInfo.processInfo.systemUptime
        var queue = makeCommandQueue()
        defer { queue.drain() }

        try queue.submitEncoder { _ in
            let cb = try submitCommandBuffer { pass in
                try encodeEncoder(pass, samples: dims.samples, T: dims.T, T1: dims.T1, T2: dims.T2, T3: dims.T3)
                try encodeEmbedding(pass, rows: prompt.count)
            }
            timing.cpuEncode = max(0, ProcessInfo.processInfo.systemUptime - t1)
            return cb
        }

        let serialDoneSource = (buffer: state, offset: Self.serialDoneByteOffset)
        let encodedSteps = try queue.runDecode(maxSteps: maxSteps) { offset, count, slot in
            try submitCommandBuffer(doneSource: serialDoneSource, doneSlot: slot) { pass in
                try encodeSteps(pass, count: count, S: dims.T3, firstRows: offset == 0 ? prompt.count : 1, target: serialDecodeTarget)
            }
        }
        if let error = queue.drain() { throw error }
        try Task.checkCancellation()

        let wallGpu = max(0, ProcessInfo.processInfo.systemUptime - t1)
        timing.encoder = min(queue.encoderGpuTime, wallGpu)
        timing.decoder = max(0, wallGpu - timing.encoder)
        let slot = state.contents().load(as: DecState.self)
        let res = decodeSlotResult(tokens: tok, pos: slot.pos, done: slot.done, promptCount: prompt.count)
        timing.tokens = res.tokens
        timing.steps = encodedSteps
        return (res.text, timing, res.hitCap)
    }

    private enum Epi: Int32 { case store = 0, swiglu = 1, glu = 2, silu = 3, residual = 4, float = 5, argmax = 6 }

    /// M5-generation GPUs prefer wider 32x64/2 tiles on long windows (M > 190, clips over ~15 s), while M1–M4 GPUs
    /// favor the narrower PR #1 tiles (verified with gemmbench on M3 Pro, M4 Pro, M5 Pro, and M5 Max).
    private static func prefersWideLongWindowTiles(_ device: MTLDevice) -> Bool {
        device.name.contains("M5")
    }

    /// Tile for the sequence matrix multiply (rows, columns, simdgroups).
    static func gemmTile(M: Int, N: Int, K: Int, paired: Bool, preferWideLongTiles: Bool = false) -> (Int, Int, Int) {
        if preferWideLongTiles && M > 190 && N >= 768 { return (32, 64, 2) }
        return switch (N, K, paired) {
        case (256, 256, false): M <= 2000 ? (16, 32, 4) : (64, 64, 8)
        case (768, 4096, false): (16, 32, 2)
        case (2304, 768, true): M <= 190 ? (16, 64, 4) : (16, 128, 4)
        case (768, 2304, false): (16, 32, 2)
        case (2304, 768, false): M <= 50 ? (8, 128, 4) : M <= 190 ? (16, 64, 4) : (16, 128, 4)
        case (768, 768, true): M <= 110 ? (16, 32, 2) : (16, 64, 4)
        case (768, 768, false): M <= 50 ? (8, 32, 2) : M <= 110 ? (16, 32, 2) : M <= 190 ? (16, 64, 4) : (32, 32, 4)
        case (2048, 768, false): M <= 80 ? (16, 32, 2) : M <= 160 ? (16, 64, 4) : (32, 32, 4)
        case (8192, 768, false): M <= 50 ? (8, 64, 2) : M <= 110 ? (16, 32, 1) : (16, 128, 4)
        default: (16, 32, 2)
        }
    }

    /// Split-K configuration when splitting K beats single-pass GEMM (uses dead `sub0` scratch; never for crossKV).
    private static func gemmSplitK(M: Int, N: Int, K: Int, epi: Epi) -> (tm: Int, tn: Int, sgs: Int, sk: Int)? {
        switch (N, K, epi) {
        case (768, 4096, .float):
            if M <= 50 { return (16, 32, 2, 4) }
            if M <= 110 { return (16, 64, 4, 2) }
            if M <= 190 { return (16, 32, 1, 4) }
            return nil
        case (768, 2304, .residual):
            if M <= 160 { return (16, 32, 2, 4) }
            return nil
        case (768, 768, .glu):
            if M <= 50 { return (8, 64, 2, 4) }
            if M <= 110 { return (16, 64, 4, 2) }
            return nil
        default:
            return nil
        }
    }

    private var gemmShapes: [(N: Int, K: Int, epi: Epi, bias: Bool)] {
        let D = cfg.encoder.dim, F = cfg.encoder.ffn
        return [(256, 256, .silu, true), (D, 4096, .float, true), (F, D, .swiglu, true), (D, F, .residual, true), (3 * D, D, .store, false),
                (D, D, .residual, true), (D, D, .glu, true), (cfg.decoder.layers * 2 * cfg.decoder.dim, D, .store, false)]
    }

    private func gemm(_ pass: Pass, _ label: String, x: (MTLBuffer, Int), mat: GemmMat, out: (MTLBuffer, Int),
                      M: Int, N: Int, K: Int, scale: Float = 1) throws {
        var params = (Int32(M), Int32(N), Int32(K), scale)
        switch mat.pick(M) {
        case let .splitK(pSplit, pRed, tm, tn, sgs, sk):
            var e = try pass.begin(label)
            e.setComputePipelineState(pSplit)
            e.setBuffer(x.0, offset: x.1, index: 0)
            e.setBuffer(mat.wBuf, offset: mat.w, index: 1)
            e.setBuffer(sub0, offset: 0, index: 2)
            e.setBytes(&params, length: 16, index: 3)
            e.dispatchThreadgroups(MTLSize(width: (N + tn - 1) / tn, height: (M + tm - 1) / tm, depth: sk),
                                   threadsPerThreadgroup: MTLSize(width: 32 * sgs, height: 1, depth: 1))
            e = try pass.begin(label)
            e.setComputePipelineState(pRed)
            e.setBuffer(sub0, offset: 0, index: 0)
            e.setBuffer(model.buffer, offset: mat.b, index: 1)
            e.setBuffer(out.0, offset: out.1, index: 2)
            e.setBytes(&params, length: 16, index: 3)
            e.dispatchThreads(MTLSize(width: N / 4, height: M, depth: 1),
                              threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
        case let .single(p, tm, tn, sgs):
            let e = try pass.begin(label)
            e.setComputePipelineState(p)
            e.setBuffer(x.0, offset: x.1, index: 0)
            e.setBuffer(mat.wBuf, offset: mat.w, index: 1)
            e.setBuffer(model.buffer, offset: mat.b, index: 2)
            e.setBuffer(out.0, offset: out.1, index: 3)
            e.setBytes(&params, length: 16, index: 4)
            e.dispatchThreadgroups(MTLSize(width: (N + tn - 1) / tn, height: (M + tm - 1) / tm, depth: 1),
                                   threadsPerThreadgroup: MTLSize(width: 32 * sgs, height: 1, depth: 1))
        }
    }

    private struct BoundState {
        var bufs = [ObjectIdentifier?](repeating: nil, count: 10)
        var offs = [Int](repeating: -1, count: 10)
        mutating func bind(_ e: MTLComputeCommandEncoder, _ buf: MTLBuffer, offset: Int, index: Int) {
            let id = ObjectIdentifier(buf)
            if bufs[index] == id {
                if offs[index] != offset {
                    e.setBufferOffset(offset, index: index)
                    offs[index] = offset
                }
            } else {
                e.setBuffer(buf, offset: offset, index: index)
                bufs[index] = id
                offs[index] = offset
            }
        }
        mutating func bytes(_ e: MTLComputeCommandEncoder, _ ptr: UnsafeRawPointer, length: Int, index: Int) {
            e.setBytes(ptr, length: length, index: index)
            bufs[index] = nil
            offs[index] = -1
        }
        mutating func reset() {
            for i in 0..<10 { bufs[i] = nil; offs[i] = -1 }
        }
    }

    private func beginPass(_ pass: Pass, _ label: String, bound: inout BoundState) throws -> MTLComputeCommandEncoder {
        let e = try pass.begin(label)
        if profiler != nil { bound.reset() }
        return e
    }

    /// y = W x for `rows` consecutive rows of x (row stride K) into rows of y (stride N). norm: offset of the RMSNorm
    /// weight in front of this matrix (for the pipelines built with NORM). xOffset: byte offset of the first row.
    private func gemv(_ pass: Pass, _ label: String, _ w: Mat, x: MTLBuffer, xOffset: Int = 0, out: MTLBuffer, N: Int, K: Int,
                      rows: Int, norm: Int = 0, indirectSlot: Int = -1,
                      stateBuf: MTLBuffer? = nil, stateOffset: Int = 0, bound: inout BoundState) throws {
        let e = try beginPass(pass, label, bound: &bound)
        let multi = rows > 1
        e.setComputePipelineState(multi ? w.multiRow : w.pipeline)
        bound.bind(e, packed, offset: w.q, index: 0)
        bound.bind(e, x, offset: xOffset, index: 1)
        bound.bind(e, packed, offset: w.s, index: 2)
        bound.bind(e, out, offset: 0, index: 3)
        var params = (Int32(N), Int32(K), Int32(rows), Float(1), Float(cfg.decoder.eps))
        bound.bytes(e, &params, length: 20, index: 4)
        bound.bind(e, stateBuf ?? state, offset: stateOffset, index: 5)
        bound.bind(e, model.buffer, offset: norm, index: 6)
        e.setThreadgroupMemoryLength(multi ? 16 : w.tgBytes, index: 0)
        let th = multi ? w.multiThreads : w.threads
        if indirectSlot >= 0 && !multi {
            e.dispatchThreadgroups(indirectBuffer: indirectArgs, indirectBufferOffset: indirectSlot * 12,
                                   threadsPerThreadgroup: MTLSize(width: th, height: 1, depth: 1))
        } else {
            let pg = multi ? w.multiPerGroup : w.perGroup
            e.dispatchThreadgroups(MTLSize(width: (N + pg - 1) / pg, height: 1, depth: 1),
                                   threadsPerThreadgroup: MTLSize(width: th, height: 1, depth: 1))
        }
    }

    private func gemvBatch(_ pass: Pass, _ label: String, _ w: Mat, _ bm: BatchMat, bufs: BatchBuffers,
                           x: MTLBuffer, out: MTLBuffer, N: Int, K: Int, batch: Int, outStride: Int, norm: Int = 0,
                           indirectSlot: Int, bound: inout BoundState) throws {
        let e = try beginPass(pass, label, bound: &bound)
        e.setComputePipelineState(bm.pipeline)
        bound.bind(e, packed, offset: w.q, index: 0)
        bound.bind(e, x, offset: 0, index: 1)
        bound.bind(e, packed, offset: w.s, index: 2)
        bound.bind(e, out, offset: 0, index: 3)
        var params = (Int32(N), Int32(K), Int32(batch), Int32(outStride), Float(1), Float(cfg.decoder.eps))
        bound.bytes(e, &params, length: 24, index: 4)
        bound.bind(e, bufs.batchState, offset: 0, index: 5)
        bound.bind(e, model.buffer, offset: norm, index: 6)
        e.setThreadgroupMemoryLength(bm.tgBytes, index: 0)
        e.dispatchThreadgroups(indirectBuffer: indirectArgs, indirectBufferOffset: indirectSlot * 12,
                               threadsPerThreadgroup: MTLSize(width: bm.threads, height: 1, depth: 1))
    }

    private func rmsnorm(_ pass: Pass, x xin: MTLBuffer, wOff: Int, y: MTLBuffer, rows: Int, D: Int, eps: Double) throws {
        let e = try pass.begin("enc rmsnorm")
        e.setComputePipelineState(encRefs.rmsnorm)
        e.setBuffer(xin, offset: 0, index: 0)
        e.setBuffer(model.buffer, offset: wOff, index: 1)
        e.setBuffer(y, offset: 0, index: 2)
        var params = (Int32(D), Float(eps))
        e.setBytes(&params, length: 8, index: 3)
        e.dispatchThreadgroups(MTLSize(width: rows, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 64, height: 1, depth: 1))
    }

    private func normRope96(_ pass: Pass, buf: (MTLBuffer, Int), rows: Int, rowStride: Int, qHeads: Int,
                            kHeads: Int, qOff: Int, kOff: Int, qwOff: Int, kwOff: Int, rope: Bool, eps: Double) throws {
        let nsg = 4
        let e = try pass.begin("qk_norm_rope96")
        e.setComputePipelineState(encRefs.qkNormRope96)
        e.setBuffer(buf.0, offset: buf.1, index: 0)
        e.setBuffer(model.buffer, offset: qwOff, index: 1)
        e.setBuffer(model.buffer, offset: kwOff, index: 2)
        e.setBuffer(encCosSin, offset: 0, index: 3)
        var params = (Int32(rowStride), Int32(qHeads), Int32(kHeads), Int32(qOff), Int32(kOff), Int32(0), Int32(rope ? 1 : 0), Float(eps))
        e.setBytes(&params, length: 32, index: 4)
        e.dispatchThreadgroups(MTLSize(width: rows, height: (qHeads + kHeads + nsg - 1) / nsg, depth: 1),
                               threadsPerThreadgroup: MTLSize(width: 32 * nsg, height: 1, depth: 1))
    }

    private func encodeEncoder(_ pass: Pass, audioBuffer: MTLBuffer? = nil, audioOffset: Int = 0,
                               crossKVBuffer: MTLBuffer? = nil, crossKVOffset: Int = 0,
                               samples: Int, T: Int, T1: Int, T2: Int, T3: Int) throws {
        let c = cfg.encoder, D = c.dim, F = c.ffn
        var e = try pass.begin("mel")
        e.setComputePipelineState(encRefs.melFrames)
        e.setBuffer(audioBuffer ?? audioBuf, offset: audioOffset, index: 0)
        e.setBuffer(model.buffer, offset: encRefs.melWindow, index: 1)
        e.setBuffer(melTw, offset: 0, index: 2)
        e.setBuffer(model.buffer, offset: encRefs.melFilters, index: 3)
        e.setBuffer(melBinRange, offset: 0, index: 4)
        e.setBuffer(melBuf, offset: 0, index: 5)
        var nt = SIMD2<Int32>(Int32(samples), Int32(T)), pg = SIMD2<Float>(Float(cfg.mel.preemphasis), Float(cfg.mel.log_guard))
        e.setBytes(&nt, length: 8, index: 6)
        e.setBytes(&pg, length: 8, index: 7)
        e.dispatchThreadgroups(MTLSize(width: (T + 3) / 4, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 128, height: 1, depth: 1))
        e = try pass.begin("mel")
        e.setComputePipelineState(encRefs.melStats)
        e.setBuffer(melBuf, offset: 0, index: 0)
        e.setBuffer(melStats, offset: 0, index: 1)
        var tFrames = Int32(T), normEps = Float(cfg.mel.norm_eps)
        e.setBytes(&tFrames, length: 4, index: 2)
        e.setBytes(&normEps, length: 4, index: 3)
        e.dispatchThreadgroups(MTLSize(width: 4, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
        e = try pass.begin("sub_conv0")
        e.setComputePipelineState(encRefs.subConv0)
        e.setBuffer(melBuf, offset: 0, index: 0)
        e.setBuffer(convW, offset: encRefs.subConv0W, index: 1)
        e.setBuffer(model.buffer, offset: encRefs.subConv0B, index: 2)
        e.setBuffer(sub0, offset: 0, index: 3)
        var d2 = SIMD2<Int32>(Int32(T), Int32(T1))
        e.setBytes(&d2, length: 8, index: 4)
        e.setBuffer(melStats, offset: 0, index: 5)
        e.dispatchThreadgroups(MTLSize(width: 1, height: 16, depth: T1), threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))

        func dw(_ input: MTLBuffer, _ output: MTLBuffer, Ti: Int, To: Int, Fi: Int, wOff: Int, bOff: Int) throws {
            e = try pass.begin("sub_dw")
            e.setComputePipelineState(encRefs.subDw)
            e.setBuffer(input, offset: 0, index: 0)
            e.setBuffer(convW, offset: wOff, index: 1)
            e.setBuffer(model.buffer, offset: bOff, index: 2)
            e.setBuffer(output, offset: 0, index: 3)
            var d3 = SIMD3<Int32>(Int32(Ti), Int32(To), Int32(Fi))
            e.setBytes(&d3, length: 16, index: 4)
            e.dispatchThreadgroups(MTLSize(width: 1, height: (Fi / 2) / 4, depth: To), threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
        }
        try dw(sub0, sub1, Ti: T1, To: T2, Fi: 64, wOff: encRefs.subDw1W, bOff: encRefs.subDw1B)
        try gemm(pass, "gemm silu 256x256", x: (sub1, 0), mat: encRefs.subPw1, out: (sub1p, 0), M: T2 * 32, N: 256, K: 256)
        try dw(sub1p, sub2, Ti: T2, To: T3, Fi: 32, wOff: encRefs.subDw2W, bOff: encRefs.subDw2B)
        try gemm(pass, "gemm silu 256x256", x: (sub2, 0), mat: encRefs.subPw2, out: (sub2p, 0), M: T3 * 16, N: 256, K: 256)
        try gemm(pass, "gemm float 768x4096", x: (sub2p, 0), mat: encRefs.subOut, out: (x, 0), M: T3, N: D, K: 4096)

        var tBytes = Int32(T3)
        for l in encRefs.layers {
            try rmsnorm(pass, x: x, wOff: l.normFF1, y: xn, rows: T3, D: D, eps: c.eps)
            try gemm(pass, "gemm swiglu 2304x768", x: (xn, 0), mat: l.ff1Gu, out: (h, 0), M: T3, N: F, K: D)
            try gemm(pass, "gemm residual 768x2304", x: (h, 0), mat: l.ff1Down, out: (x, 0), M: T3, N: D, K: F, scale: 0.5)
            try rmsnorm(pass, x: x, wOff: l.normSelfAtt, y: xn, rows: T3, D: D, eps: c.eps)
            try gemm(pass, "gemm store 2304x768", x: (xn, 0), mat: l.attnQkv, out: (qkv, 0), M: T3, N: 3 * D, K: D)
            try normRope96(pass, buf: (qkv, 0), rows: T3, rowStride: 3 * D, qHeads: c.heads, kHeads: c.heads, qOff: 0, kOff: D,
                           qwOff: l.attnQn, kwOff: l.attnKn, rope: true, eps: c.eps)
            e = try pass.begin("attn_enc")
            e.setComputePipelineState(encRefs.attnEnc)
            e.setBuffer(qkv, offset: 0, index: 0)
            e.setBuffer(ah, offset: 0, index: 1)
            e.setBytes(&tBytes, length: 4, index: 2)
            e.dispatchThreadgroups(MTLSize(width: (T3 + 31) / 32, height: c.heads, depth: 1), threadsPerThreadgroup: MTLSize(width: 128, height: 1, depth: 1))
            try gemm(pass, "gemm residual 768x768", x: (ah, 0), mat: l.attnO, out: (x, 0), M: T3, N: D, K: D)
            try rmsnorm(pass, x: x, wOff: l.normConv, y: xn, rows: T3, D: D, eps: c.eps)
            try gemm(pass, "gemm glu 768x768", x: (xn, 0), mat: l.convPw1, out: (g, 0), M: T3, N: D, K: D)
            e = try pass.begin("dwconv_silu")
            e.setComputePipelineState(encRefs.dwconvSilu)
            e.setBuffer(g, offset: 0, index: 0)
            e.setBuffer(convW, offset: l.convDwW, index: 1)
            e.setBuffer(model.buffer, offset: l.convDwB, index: 2)
            e.setBuffer(g2, offset: 0, index: 3)
            e.setBytes(&tBytes, length: 4, index: 4)
            e.dispatchThreadgroups(MTLSize(width: D / 256, height: (T3 + 3) / 4, depth: 1), threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
            try gemm(pass, "gemm residual 768x768", x: (g2, 0), mat: l.convPw2, out: (x, 0), M: T3, N: D, K: D)
            try rmsnorm(pass, x: x, wOff: l.normFF2, y: xn, rows: T3, D: D, eps: c.eps)
            try gemm(pass, "gemm swiglu 2304x768", x: (xn, 0), mat: l.ff2Gu, out: (h, 0), M: T3, N: F, K: D)
            try gemm(pass, "gemm residual 768x2304", x: (h, 0), mat: l.ff2Down, out: (x, 0), M: T3, N: D, K: F, scale: 0.5)
        }
        try rmsnorm(pass, x: x, wOff: encRefs.encOutNorm, y: enc, rows: T3, D: D, eps: c.eps)

        let dc = cfg.decoder, DD = dc.dim
        try gemm(pass, "gemm store \(dc.layers * 2 * DD)x\(D)", x: (enc, 0), mat: encRefs.crossKV, out: (sub0, 0), M: T3, N: dc.layers * 2 * DD, K: D)
        e = try pass.begin("cross_kv_norm_transpose")
        e.setComputePipelineState(encRefs.crossKVNormTranspose)
        e.setBuffer(sub0, offset: 0, index: 0)
        e.setBuffer(crossKNW, offset: 0, index: 1)
        e.setBuffer(crossKVBuffer ?? crossKV, offset: crossKVOffset, index: 2)
        var ckvParams = (Int32(T3), Int32(maxT3), Int32(dc.layers), Int32(dc.heads), Float(dc.eps))
        e.setBytes(&ckvParams, length: 20, index: 3)
        e.dispatchThreadgroups(MTLSize(width: T3, height: dc.layers, depth: 1),
                               threadsPerThreadgroup: MTLSize(width: 32 * dc.heads, height: 1, depth: 1))
        // reset the self-attention cache is unnecessary: positions are written before they are read
    }

    private func writeIndirectArgs(
        qkvPG: Int, selfOPG: Int, crossQPG: Int, crossOPG: Int, gateUpPG: Int, downPG: Int, headPG: Int,
        attnY: Int, idle: Bool
    ) {
        let dc = cfg.decoder, DD = dc.dim
        let qkvN = (dc.heads + 2 * dc.kv_heads) * dc.head_dim
        func grid(_ N: Int, _ pg: Int) -> UInt32 { UInt32((N + pg - 1) / pg) }
        let dims: [(UInt32, UInt32)] = [
            (grid(qkvN, qkvPG), 1),
            (UInt32(dec.selfAttnOneGroups), UInt32(attnY)),
            (grid(DD, selfOPG), 1),
            (grid(DD, crossQPG), 1),
            (UInt32(dc.heads), UInt32(attnY)),
            (grid(DD, crossOPG), 1),
            (grid(dc.ffn, gateUpPG), 1),
            (grid(DD, downPG), 1),
            (grid(dc.vocab, headPG), 1),
            (1, 1)
        ]
        let p = indirectArgs.contents().assumingMemoryBound(to: UInt32.self)
        for (i, d) in dims.enumerated() {
            p[i * 3] = idle ? 0 : d.0
            p[i * 3 + 1] = idle ? 0 : d.1
            p[i * 3 + 2] = idle ? 0 : 1
        }
    }

    private func initIndirectArgs(idle: Bool) {
        let l0 = dec.layers[0]
        writeIndirectArgs(
            qkvPG: l0.qkv.perGroup, selfOPG: l0.selfO.perGroup, crossQPG: l0.crossQ.perGroup,
            crossOPG: l0.crossO.perGroup, gateUpPG: l0.gateUp.perGroup, downPG: l0.down.perGroup,
            headPG: dec.head.perGroup, attnY: 1, idle: idle
        )
    }

    private func initBatchIndirectArgs(mats: BatchMatSet, batch: Int, idle: Bool) {
        writeIndirectArgs(
            qkvPG: mats.qkv.perGroup, selfOPG: mats.selfO.perGroup, crossQPG: mats.crossQ.perGroup,
            crossOPG: mats.crossO.perGroup, gateUpPG: mats.gateUp.perGroup, downPG: mats.down.perGroup,
            headPG: mats.head.perGroup, attnY: batch, idle: idle
        )
    }

    public func stepCost(steps: Int, S: Int, idle: Bool) throws -> Double {
        guard steps > 0, S >= (idle ? 0 : 1), S <= maxT3 else { throw EngineRuntimeError.invalidStepCostParameters }
        let tok = tokens.contents().assumingMemoryBound(to: Int32.self)
        for i in 0..<maxLen { tok[i] = Int32(100 + i) }
        let initial = DecState(pos: 0, done: idle ? 1 : 0, promptLen: 1, maxLen: Int32(maxLen), eos: -1)
        state.contents().storeBytes(of: initial, as: DecState.self)
        initIndirectArgs(idle: idle)
        return try autoreleasepool {
            let cb = try makeCommandBuffer()
            let pass = try Pass(cb)
            defer { pass.end() }
            try encodeSteps(pass, count: steps, S: S, firstRows: 1, target: serialDecodeTarget)
            pass.end()
            cb.commit()
            cb.waitUntilCompleted()
            if let error = Self.commandBufferError(cb) { throw error }
            return (cb.gpuEndTime - cb.gpuStartTime) * 1000 / Double(steps)
        }
    }

    /// x = embeddings of the prompt's tokens, one row each (later steps load theirs in dec_next).
    private func encodeEmbedding(_ pass: Pass, tokensBuffer: MTLBuffer? = nil, tokensOffset: Int = 0,
                                 stateBuffer: MTLBuffer? = nil, stateOffset: Int = 0, rows: Int) throws {
        var M = Int32(rows)
        let e = try pass.begin("dec_embed")
        e.setComputePipelineState(dec.embedRow)
        e.setBuffer(model.buffer, offset: dec.embed, index: 0)
        e.setBuffer(tokensBuffer ?? tokens, offset: tokensOffset, index: 1)
        e.setBuffer(xd, offset: 0, index: 2)
        e.setBuffer(stateBuffer ?? state, offset: stateOffset, index: 3)
        e.setBytes(&M, length: 4, index: 4)
        e.dispatchThreads(MTLSize(width: rows * cfg.decoder.dim, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
    }

    /// Destination buffers and dispatch mode for `encodeSteps`, shared by serial decoding and batch step-0 prefill.
    private struct SingleDecodeTarget {
        let tokens: (buffer: MTLBuffer, offset: Int)
        let state: (buffer: MTLBuffer, offset: Int)
        let cacheK: (buffer: MTLBuffer, baseOffset: Int)
        let cacheV: (buffer: MTLBuffer, baseOffset: Int)
        let crossKV: (buffer: MTLBuffer, baseOffset: Int)
        let nextXD: (buffer: MTLBuffer, offset: Int)
        let numIndirect: Int32
    }

    private var serialDecodeTarget: SingleDecodeTarget {
        SingleDecodeTarget(
            tokens: (tokens, 0),
            state: (state, 0),
            cacheK: (cacheK, 0),
            cacheV: (cacheV, 0),
            crossKV: (crossKV, 0),
            nextXD: (xd, 0),
            numIndirect: 10
        )
    }

    /// `count` batched autoregressive decoder steps across `batch` independent chunks (1 token per active chunk per step).
    private func encodeBatchSteps(
        _ pass: Pass, bufs: BatchBuffers,
        pipelines: BatchPipelines, batch: Int, count: Int
    ) throws {
        let dc = cfg.decoder, DD = dc.dim
        let qkvN = (dc.heads + 2 * dc.kv_heads) * dc.head_dim
        var eps = Float(dc.eps), maxEncoderFrames = Int32(maxT3)
        var cacheStrideHalf = Int32(bufs.cacheSlotBytes / 2)
        var crossStrideHalf = Int32(bufs.crossKVSlotBytes / 2)
        let mats = pipelines.mats
        var numHeadPairs = Int32(mats.headPairs)
        var numIndirect = Int32(10)
        let selfAttnOneSize = MTLSize(width: dec.selfAttnOneThreads, height: 1, depth: 1)
        let crossAttnSize = MTLSize(width: dec.crossAttnThreads, height: 1, depth: 1)
        var bound = BoundState()

        for _ in 0..<count {
            for l in dec.layers {
                try gemvBatch(pass, "gemv_batch qkv (norm)", l.qkv, mats.qkv, bufs: bufs, x: bufs.xd, out: dqkv, N: qkvN, K: DD,
                              batch: batch, outStride: qkvN, norm: l.inputNorm, indirectSlot: 0, bound: &bound)
                var e = try beginPass(pass, "dec_self_attn_one_batch", bound: &bound)
                e.setComputePipelineState(pipelines.core.selfAttnOneBatch)
                bound.bind(e, dqkv, offset: 0, index: 0)
                bound.bind(e, model.buffer, offset: l.qNorm, index: 1)
                bound.bind(e, model.buffer, offset: l.kNorm, index: 2)
                bound.bind(e, decCosSin, offset: 0, index: 3)
                bound.bind(e, bufs.cacheK, offset: l.cache, index: 4)
                bound.bind(e, bufs.cacheV, offset: l.cache, index: 5)
                bound.bind(e, bufs.batchState, offset: 0, index: 6)
                bound.bytes(e, &eps, length: 4, index: 7)
                bound.bind(e, dah, offset: 0, index: 8)
                bound.bytes(e, &cacheStrideHalf, length: 4, index: 9)
                e.dispatchThreadgroups(indirectBuffer: indirectArgs, indirectBufferOffset: 1 * 12,
                                       threadsPerThreadgroup: selfAttnOneSize)

                try gemvBatch(pass, "gemv_batch self.o", l.selfO, mats.selfO, bufs: bufs, x: dah, out: bufs.xd, N: DD, K: DD,
                              batch: batch, outStride: DD, indirectSlot: 2, bound: &bound)
                try gemvBatch(pass, "gemv_batch cross.q (norm)", l.crossQ, mats.crossQ, bufs: bufs, x: bufs.xd, out: dq, N: DD, K: DD,
                              batch: batch, outStride: DD, norm: l.crossNorm, indirectSlot: 3, bound: &bound)

                e = try beginPass(pass, "dec_cross_attn_batch", bound: &bound)
                e.setComputePipelineState(pipelines.core.crossAttnBatch)
                bound.bind(e, dq, offset: 0, index: 0)
                bound.bind(e, model.buffer, offset: l.crossQNorm, index: 1)
                bound.bind(e, bufs.crossKV, offset: l.crossKV, index: 2)
                bound.bind(e, dah, offset: 0, index: 3)
                bound.bind(e, bufs.batchState, offset: 0, index: 4)
                bound.bytes(e, &eps, length: 4, index: 5)
                bound.bytes(e, &maxEncoderFrames, length: 4, index: 6)
                bound.bytes(e, &crossStrideHalf, length: 4, index: 7)
                e.dispatchThreadgroups(indirectBuffer: indirectArgs, indirectBufferOffset: 4 * 12,
                                       threadsPerThreadgroup: crossAttnSize)

                try gemvBatch(pass, "gemv_batch cross.o", l.crossO, mats.crossO, bufs: bufs, x: dah, out: bufs.xd, N: DD, K: DD,
                              batch: batch, outStride: DD, indirectSlot: 5, bound: &bound)
                try gemvBatch(pass, "gemv_batch gate-up (norm)", l.gateUp, mats.gateUp, bufs: bufs, x: bufs.xd, out: dh, N: dc.ffn, K: DD,
                              batch: batch, outStride: dc.ffn, norm: l.mlpNorm, indirectSlot: 6, bound: &bound)
                try gemvBatch(pass, "gemv_batch down", l.down, mats.down, bufs: bufs, x: dh, out: bufs.xd, N: DD, K: dc.ffn,
                              batch: batch, outStride: DD, indirectSlot: 7, bound: &bound)
            }
            try gemvBatch(pass, "gemv_batch head (norm)", dec.head, mats.head, bufs: bufs, x: bufs.xd, out: bufs.logits, N: dc.vocab, K: DD,
                          batch: batch, outStride: mats.headPairs, norm: dec.finalNorm, indirectSlot: 8, bound: &bound)
            let e = try beginPass(pass, "dec_next_batch", bound: &bound)
            e.setComputePipelineState(pipelines.core.nextBatch)
            bound.bind(e, bufs.logits, offset: 0, index: 0)
            bound.bind(e, bufs.tokens, offset: 0, index: 1)
            bound.bind(e, bufs.batchState, offset: 0, index: 2)
            bound.bytes(e, &numHeadPairs, length: 4, index: 3)
            bound.bind(e, model.buffer, offset: dec.embed, index: 4)
            bound.bind(e, bufs.xd, offset: 0, index: 5)
            bound.bind(e, indirectArgs, offset: 0, index: 6)
            bound.bytes(e, &numIndirect, length: 4, index: 7)
            e.dispatchThreadgroups(indirectBuffer: indirectArgs, indirectBufferOffset: 9 * 12,
                                   threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
        }
    }

    /// `count` decoder steps, the first feeding `firstRows` tokens (the prompt) and the rest one each. Every kernel reads
    /// the position from `target.state`, so the CPU needs to know nothing about where decoding has got to.
    private func encodeSteps(
        _ pass: Pass, count: Int, S: Int, firstRows: Int, target: SingleDecodeTarget
    ) throws {
        let dc = cfg.decoder, DD = dc.dim
        let qkvN = (dc.heads + 2 * dc.kv_heads) * dc.head_dim
        var sBytes = Int32(S), eps = Float(dc.eps), maxEncoderFrames = Int32(maxT3)
        var numHeadPairs = Int32((dc.vocab + dec.head.perGroup - 1) / dec.head.perGroup)
        var numIndirect = target.numIndirect
        let selfAttnSize = MTLSize(width: dec.selfAttnThreads, height: 1, depth: 1)
        let selfAttnOneSize = MTLSize(width: dec.selfAttnOneThreads, height: 1, depth: 1)
        let crossAttnSize = MTLSize(width: dec.crossAttnThreads, height: 1, depth: 1)
        var bound = BoundState()
        for step in 0..<count {
            let rows = step == 0 ? firstRows : 1
            let indirect = target.numIndirect > 0 && rows == 1
            var M = Int32(rows)
            let heads = MTLSize(width: dc.heads, height: rows, depth: 1)
            for l in dec.layers {
                try gemv(pass, "gemv qkv (norm)", l.qkv, x: xd, out: dqkv, N: qkvN, K: DD, rows: rows, norm: l.inputNorm,
                         indirectSlot: indirect ? 0 : -1,
                         stateBuf: target.state.buffer, stateOffset: target.state.offset, bound: &bound)
                var e: MTLComputeCommandEncoder
                if rows == 1 {
                    e = try beginPass(pass, "dec_self_attn (one)", bound: &bound)
                    e.setComputePipelineState(dec.selfAttnOne)
                } else {
                    e = try beginPass(pass, "dec_prep", bound: &bound)
                    e.setComputePipelineState(dec.prep)
                }
                bound.bind(e, dqkv, offset: 0, index: 0)
                bound.bind(e, model.buffer, offset: l.qNorm, index: 1)
                bound.bind(e, model.buffer, offset: l.kNorm, index: 2)
                bound.bind(e, decCosSin, offset: 0, index: 3)
                bound.bind(e, target.cacheK.buffer, offset: target.cacheK.baseOffset + l.cache, index: 4)
                bound.bind(e, target.cacheV.buffer, offset: target.cacheV.baseOffset + l.cache, index: 5)
                bound.bind(e, target.state.buffer, offset: target.state.offset, index: 6)
                bound.bytes(e, &eps, length: 4, index: 7)
                if rows == 1 {
                    bound.bind(e, dah, offset: 0, index: 8)
                    if indirect {
                        e.dispatchThreadgroups(indirectBuffer: indirectArgs, indirectBufferOffset: 1 * 12,
                                               threadsPerThreadgroup: selfAttnOneSize)
                    } else {
                        e.dispatchThreadgroups(MTLSize(width: dec.selfAttnOneGroups, height: 1, depth: 1),
                                               threadsPerThreadgroup: selfAttnOneSize)
                    }
                } else {
                    bound.bytes(e, &M, length: 4, index: 8)
                    e.dispatchThreadgroups(MTLSize(width: dc.heads + dc.kv_heads, height: rows, depth: 1),
                                           threadsPerThreadgroup: MTLSize(width: 32, height: 1, depth: 1))
                    e = try beginPass(pass, "dec_self_attn", bound: &bound)
                    e.setComputePipelineState(dec.selfAttn)
                    bound.bind(e, dqkv, offset: 0, index: 0)
                    bound.bind(e, target.cacheK.buffer, offset: target.cacheK.baseOffset + l.cache, index: 1)
                    bound.bind(e, target.cacheV.buffer, offset: target.cacheV.baseOffset + l.cache, index: 2)
                    bound.bind(e, dah, offset: 0, index: 3)
                    bound.bind(e, target.state.buffer, offset: target.state.offset, index: 4)
                    bound.bytes(e, &M, length: 4, index: 5)
                    e.dispatchThreadgroups(heads, threadsPerThreadgroup: selfAttnSize)
                }
                try gemv(pass, "gemv self.o", l.selfO, x: dah, out: xd, N: DD, K: DD, rows: rows,
                         indirectSlot: indirect ? 2 : -1,
                         stateBuf: target.state.buffer, stateOffset: target.state.offset, bound: &bound)
                try gemv(pass, "gemv cross.q (norm)", l.crossQ, x: xd, out: dq, N: DD, K: DD, rows: rows, norm: l.crossNorm,
                         indirectSlot: indirect ? 3 : -1,
                         stateBuf: target.state.buffer, stateOffset: target.state.offset, bound: &bound)
                e = try beginPass(pass, "dec_cross_attn", bound: &bound)
                e.setComputePipelineState(dec.crossAttn)
                bound.bind(e, dq, offset: 0, index: 0)
                bound.bind(e, model.buffer, offset: l.crossQNorm, index: 1)
                bound.bind(e, target.crossKV.buffer, offset: target.crossKV.baseOffset + l.crossKV, index: 2)
                bound.bind(e, dah, offset: 0, index: 3)
                bound.bind(e, target.state.buffer, offset: target.state.offset, index: 4)
                bound.bytes(e, &sBytes, length: 4, index: 5)
                bound.bytes(e, &eps, length: 4, index: 6)
                bound.bytes(e, &maxEncoderFrames, length: 4, index: 7)
                if indirect {
                    e.dispatchThreadgroups(indirectBuffer: indirectArgs, indirectBufferOffset: 4 * 12,
                                           threadsPerThreadgroup: crossAttnSize)
                } else {
                    e.dispatchThreadgroups(heads, threadsPerThreadgroup: crossAttnSize)
                }
                try gemv(pass, "gemv cross.o", l.crossO, x: dah, out: xd, N: DD, K: DD, rows: rows,
                         indirectSlot: indirect ? 5 : -1,
                         stateBuf: target.state.buffer, stateOffset: target.state.offset, bound: &bound)
                try gemv(pass, "gemv gate-up (norm)", l.gateUp, x: xd, out: dh, N: dc.ffn, K: DD, rows: rows, norm: l.mlpNorm,
                         indirectSlot: indirect ? 6 : -1,
                         stateBuf: target.state.buffer, stateOffset: target.state.offset, bound: &bound)
                try gemv(pass, "gemv down", l.down, x: dh, out: xd, N: DD, K: dc.ffn, rows: rows,
                         indirectSlot: indirect ? 7 : -1,
                         stateBuf: target.state.buffer, stateOffset: target.state.offset, bound: &bound)
            }
            try gemv(pass, "gemv head (norm)", dec.head, x: xd, xOffset: (rows - 1) * DD * 4, out: logits, N: dc.vocab, K: DD, rows: 1,
                     norm: dec.finalNorm, indirectSlot: indirect ? 8 : -1,
                     stateBuf: target.state.buffer, stateOffset: target.state.offset, bound: &bound)
            let e = try beginPass(pass, "dec_next", bound: &bound)
            e.setComputePipelineState(dec.next)
            bound.bind(e, logits, offset: 0, index: 0)
            bound.bind(e, target.tokens.buffer, offset: target.tokens.offset, index: 1)
            bound.bind(e, target.state.buffer, offset: target.state.offset, index: 2)
            bound.bytes(e, &numHeadPairs, length: 4, index: 3)
            bound.bind(e, model.buffer, offset: dec.embed, index: 4)
            bound.bind(e, target.nextXD.buffer, offset: target.nextXD.offset, index: 5)
            bound.bind(e, indirectArgs, offset: 0, index: 6)
            bound.bytes(e, &numIndirect, length: 4, index: 7)
            if indirect {
                e.dispatchThreadgroups(indirectBuffer: indirectArgs, indirectBufferOffset: 9 * 12,
                                       threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
            } else {
                e.dispatchThreadgroups(MTLSize(width: 1, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
            }
        }
    }

    private func warmPipelines(preferWideLongTiles: Bool) throws {
        for shape in gemmShapes {
            for M in [38, 75, 138, 400, 4600] {
                if let sk = Engine.gemmSplitK(M: M, N: shape.N, K: shape.K, epi: shape.epi) {
                    _ = try gpu.pipeline("gemm_splitk\(sk.sk)_\(sk.tm)x\(sk.tn)_\(sk.sgs)", ints: [0: shape.epi.rawValue], bools: [1: shape.bias])
                    _ = try gpu.pipeline("gemm_splitk\(sk.sk)_reduce", ints: [0: shape.epi.rawValue], bools: [1: shape.bias])
                } else {
                    let (tm, tn, sgs) = Engine.gemmTile(
                        M: M, N: shape.N, K: shape.K,
                        paired: shape.epi == .swiglu || shape.epi == .glu,
                        preferWideLongTiles: preferWideLongTiles
                    )
                    _ = try gpu.pipeline("gemm_\(tm)x\(tn)_\(sgs)", ints: [0: shape.epi.rawValue], bools: [1: shape.bias])
                }
            }
        }
        for name in ["rmsnorm_rows", "qk_norm_rope96", "attn_enc", "dwconv_silu", "sub_conv0", "sub_dw",
                     "mel_frames", "mel_stats", "cross_kv_norm_transpose", "quantize_rows", "quantize_rows_q4",
                     "dec_prep", "dec_self_attn", "dec_self_attn_one", "dec_cross_attn", "dec_next", "dec_embed"] {
            _ = try gpu.pipeline(name)
        }
    }
}
