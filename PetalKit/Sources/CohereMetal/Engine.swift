import Foundation
import Metal

/// Cohere Transcribe 2.0 Nano on the GPU: audio in, text out. Not thread-safe; one transcription at a time.
public final class Engine {
    public enum Mode: String { case verbatim, clean }

    public struct Timing {
        public var mel: Double = 0, encoder: Double = 0, decoder: Double = 0, cpuEncode: Double = 0, tokens = 0, steps = 0
        public var total: Double { mel + encoder + decoder }
        public init() {}
    }

    let gpu: GPU
    public let model: Model
    public var device: MTLDevice { gpu.device }
    private let detok: Detokenizer
    /// When set, every operation is timed on the GPU (slower; for finding where the time goes).
    public var profiler: Profiler?
    private let cfg: Model.Config

    // sizes
    static let maxClipSeconds = 35.0
    private let maxFrames: Int, maxT1: Int, maxT2: Int, maxT3: Int, maxLen: Int

    // encoder buffers
    private let audioBuf, melBuf, melStats, melCos, melSin, sub0, sub1, sub1p, sub2, sub2p: MTLBuffer
    private let x, xn, h, qkv, ah, g, g2, enc: MTLBuffer
    private let encCos, encSin, decCos, decSin: MTLBuffer
    // decoder buffers
    private let crossKV, xd, dqkv, dah, dq, dh, logits, cacheK, cacheV, tokens, state: MTLBuffer
    /// Decoder rows fed per step at most (Kernels.metal MAX_ROWS): the first step feeds the whole prompt.
    static let maxRows = 8
    // The decoder's matrices re-packed at load (see quantizeDecoder), and what each step needs, resolved once.
    private var packed: MTLBuffer!
    private var dec: DecoderRefs!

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
        audioBuf = b(Int(Engine.maxClipSeconds * 16000 + 16000) * 4)
        melBuf = b(maxFrames * 128 * 4)
        melStats = b(128 * 8)
        // DFT table over the window's 400 samples (they sit at 56..<456 of the 512-point frame), window folded in
        let win = model.floats("mel.window"), nb = cfg.mel.n_fft / 2 + 1, left = (cfg.mel.n_fft - win.count) / 2
        var cosT = [Float](repeating: 0, count: win.count * nb), sinT = cosT
        for i in 0..<win.count {
            for k in 0..<nb {
                let a = 2 * Double.pi * Double(k) * Double(i + left) / Double(cfg.mel.n_fft)
                cosT[i * nb + k] = Float(Double(win[i]) * cos(a))
                sinT[i * nb + k] = Float(Double(win[i]) * sin(a))
            }
        }
        melCos = device.makeBuffer(bytes: cosT, length: cosT.count * 4)!
        melSin = device.makeBuffer(bytes: sinT, length: sinT.count * 4)!
        sub0 = b(maxT1 * 64 * 256 * 2)
        sub1 = b(maxT2 * 32 * 256 * 2)
        sub1p = b(maxT2 * 32 * 256 * 2)
        sub2 = b(maxT3 * 16 * 256 * 2)
        sub2p = b(maxT3 * 16 * 256 * 2)
        x = b(maxT3 * D * 4)
        xn = b(maxT3 * D * 2)
        h = b(maxT3 * F * 2)
        qkv = b((maxT3 + 32) * 3 * D * 2)  // attn_enc reads queries in blocks of 32
        ah = b(maxT3 * D * 2)
        g = b(maxT3 * D * 2)
        g2 = b(maxT3 * D * 2)
        enc = b(maxT3 * D * 2)
        crossKV = b(L * maxT3 * 2 * DD * 2)
        let R = Engine.maxRows
        xd = b(R * DD * 4)
        dqkv = b(R * (cfg.decoder.heads + 2 * cfg.decoder.kv_heads) * cfg.decoder.head_dim * 2)
        dah = b(R * DD * 2)
        dq = b(R * DD * 2)
        dh = b(R * cfg.decoder.ffn * 2)
        logits = b(cfg.decoder.vocab * 4)
        cacheK = b(L * cfg.decoder.kv_heads * maxLen * cfg.decoder.head_dim * 2)
        cacheV = b(L * cfg.decoder.kv_heads * maxLen * cfg.decoder.head_dim * 2)
        tokens = b(maxLen * 4)
        state = b(32)

        func ropeTables(_ positions: Int, _ headDim: Int, _ theta: Double) -> (MTLBuffer, MTLBuffer) {
            let half = headDim / 2
            var c = [Float](repeating: 0, count: positions * half), s = c
            for p in 0..<positions {
                for i in 0..<half {
                    let inv = 1.0 / pow(theta, Double(2 * i) / Double(headDim))
                    let a = Double(p) * Double(Float(inv))  // torch computes inv_freq in fp32
                    c[p * half + i] = Float(cos(Double(Float(a))))
                    s[p * half + i] = Float(sin(Double(Float(a))))
                }
            }
            return (device.makeBuffer(bytes: c, length: c.count * 4)!, device.makeBuffer(bytes: s, length: s.count * 4)!)
        }
        (encCos, encSin) = ropeTables(maxT3 + 8, D / cfg.encoder.heads, cfg.encoder.rope_theta)
        (decCos, decSin) = ropeTables(maxLen + 8, cfg.decoder.head_dim, cfg.decoder.rope_theta)
        try warmPipelines()
        guard cfg.decoder.dim == 1024 else { throw EngineError.badModel("dec_next expects a decoder width of 1024") }
        guard cfg.prompts.values.allSatisfy({ $0.count <= Engine.maxRows }) else { throw EngineError.badModel("prompt longer than \(Engine.maxRows)") }
        try quantizeDecoder(int4: int4, rows: rows)
    }

    /// The decoder's matrices, by role. Each is stored as int8 (a scale per row) or 4-bit (a scale and offset per group
    /// of 32), chosen per role: `int4` lists the roles kept at 4 bits.
    public enum Role: String, CaseIterable { case qkv, selfO = "self-o", crossQ = "cross-q", crossO = "cross-o", gateUp = "gate-up", down, head }

    /// One quantised matrix in `packed`, with the pipelines that multiply by it: one token, or several (the prompt).
    private struct Mat {
        let q: Int, s: Int  // offsets of the packed weights and of the scales
        let pipeline: MTLComputePipelineState
        let rowsPerSimdgroup: Int
        let multiRow: MTLComputePipelineState  // one row per simdgroup, up to maxRows tokens
    }

    /// Everything a decoder step binds, so encoding a step does no lookups.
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
    }

    /// Makes the quantised copies of the decoder's matrices on the GPU. The tied embedding gets a copy for the output
    /// head; the fp16 original stays for looking up token embeddings.
    private func quantizeDecoder(int4: Set<Role>, rows rowChoice: [Role: Int]) throws {
        let dc = cfg.decoder
        let names: [(Role, String)] = [(.qkv, "self.qkv.w"), (.selfO, "self.o.w"), (.crossQ, "cross.q.w"), (.crossO, "cross.o.w"),
                                       (.gateUp, "mlp.gu.w"), (.down, "mlp.down.w")]
        var jobs: [(role: Role, name: String)] = [(.head, "dec.embed")]
        for i in 0..<dc.layers { jobs += names.map { ($0.0, "dec.\(i).\($0.1)") } }

        var at: [String: (q: Int, s: Int)] = [:]
        var size = 0
        for job in jobs {
            let shape = model.entries[job.name]!.shape, rows = shape[0], K = shape[1]
            let four = int4.contains(job.role)
            let q = size, sc = q + (four ? rows * K / 2 : rows * K)
            size = (sc + (four ? rows * K / 32 * 4 : rows * 4) + 255) / 256 * 256
            at[job.name] = (q, sc)
        }
        let buffer = gpu.device.makeBuffer(length: size, options: .storageModeShared)!
        let cb = gpu.queue.makeCommandBuffer()!
        let e = cb.makeComputeCommandEncoder()!
        let q8Pipe = try gpu.pipeline("quantize_rows"), q4Pipe = try gpu.pipeline("quantize_rows_q4")
        for job in jobs {
            let shape = model.entries[job.name]!.shape, (q, sc) = at[job.name]!
            var K = Int32(shape[1])
            e.setBuffer(model.buffer, offset: model.offset(job.name), index: 0)
            e.setBuffer(buffer, offset: q, index: 1)
            e.setBuffer(buffer, offset: sc, index: 2)
            e.setBytes(&K, length: 4, index: 3)
            if int4.contains(job.role) {
                e.setComputePipelineState(q4Pipe)
                e.dispatchThreads(MTLSize(width: shape[1] / 32, height: shape[0], depth: 1), threadsPerThreadgroup: MTLSize(width: 32, height: 8, depth: 1))
            } else {
                e.setComputePipelineState(q8Pipe)
                e.dispatchThreadgroups(MTLSize(width: shape[0], height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
            }
        }
        e.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()
        if let error = cb.error { throw error }
        packed = buffer

        func mat(_ name: String, _ role: Role) throws -> Mat {
            let (epi, norm): (Epi, Bool) = switch role {
            case .qkv, .crossQ: (.store, true)
            case .selfO, .crossO, .down: (.residual, false)
            case .gateUp: (.swiglu, true)
            case .head: (.float, true)
            }
            let four = int4.contains(role), rows = rowChoice[role] ?? (four ? (role == .head ? 2 : 1) : role == .gateUp ? 2 : 4)
            let kind = four ? "q4" : "q8"
            let pipeline = try gpu.pipeline("gemv_\(kind)_r\(rows)", ints: [0: epi.rawValue], bools: [2: true, 4: norm])
            let multiRow = try gpu.pipeline("gemv_\(kind)_r1_rows", ints: [0: epi.rawValue], bools: [2: true, 4: norm])
            let (q, sc) = at[name]!
            return Mat(q: q, s: sc, pipeline: pipeline, rowsPerSimdgroup: rows, multiRow: multiRow)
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
            next: try gpu.pipeline("dec_next"), embedRow: try gpu.pipeline("dec_embed"))
    }

    // MARK: - public API

    /// Transcribes 16 kHz mono samples in [-1, 1). Pass `language` (ISO 639-1 code such as `"en"`, `"fr"`, `"es"`) or `nil` for auto-detect.
    public func transcribe(_ audio: [Float], mode: Mode = .clean, language: String? = nil) throws -> (text: String, timing: Timing) {
        var timing = Timing()
        let limit = Int((cfg.mel.max_clip_s - cfg.mel.overlap_s) * 16000)
        let chunks = audio.count <= limit ? [audio[...]] : Engine.split(audio, config: cfg.mel)
        var texts: [String] = []
        for chunk in chunks {
            let (text, t) = try transcribeChunk(Array(chunk), mode: mode, language: language)
            timing.mel += t.mel; timing.encoder += t.encoder; timing.decoder += t.decoder
            timing.tokens += t.tokens; timing.steps += t.steps; timing.cpuEncode += t.cpuEncode
            if !text.isEmpty { texts.append(text) }
        }
        return (texts.joined(separator: " "), timing)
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

    // MARK: - one chunk

    private func transcribeChunk(_ audio: [Float], mode: Mode, language: String?) throws -> (String, Timing) {
        var timing = Timing()
        let t0 = Date()
        let T = audio.count / cfg.mel.hop  // the frames the extractor keeps
        guard T >= 2 else { return ("", timing) }
        let T1 = (T - 1) / 2 + 1, T2 = (T1 - 1) / 2 + 1, T3 = (T2 - 1) / 2 + 1
        audio.withUnsafeBytes { _ = memcpy(audioBuf.contents(), $0.baseAddress!, $0.count) }
        timing.mel = Date().timeIntervalSince(t0)  // the copy; the features themselves are made on the GPU

        // decoder state
        let promptKey = language.map { "\(mode.rawValue):\($0)" } ?? "\(mode.rawValue):auto"
        let prompt = cfg.prompts[promptKey] ?? cfg.prompts[mode.rawValue]!
        let tok = tokens.contents().assumingMemoryBound(to: Int32.self)
        for (i, id) in prompt.enumerated() { tok[i] = Int32(id) }
        let st = state.contents().assumingMemoryBound(to: Int32.self)
        st[0] = Int32(prompt.count - 1); st[1] = 0; st[2] = Int32(prompt.count); st[3] = Int32(maxLen); st[4] = Int32(cfg.eos)

        let t1 = Date()
        let cb = gpu.queue.makeCommandBuffer()!
        let pass = Pass(cb, profiler: profiler)
        try encodeEncoder(pass, samples: audio.count, T: T, T1: T1, T2: T2, T3: T3)
        encodeEmbedding(pass, rows: prompt.count)
        pass.end()
        cb.commit()
        timing.cpuEncode = Date().timeIntervalSince(t1)

        // Decoder steps (the first feeds the whole prompt, each later one a token), committed in chunks as they are
        // encoded so the GPU never waits for the CPU. Up to an estimate of the length (speech runs at about 5 tokens a
        // second) nothing waits; past it, chunks are smaller and one runs while the next is encoded, with `done` checked
        // between them. Steps after the end token return at once, but still cost their launches (~40 µs each).
        let maxSteps = maxLen - prompt.count
        let estimate = min(1 + Int(Double(audio.count) / 16000 * 5) + 4, maxSteps)
        var encodedSteps = 0
        var inflight: [MTLCommandBuffer] = [cb]
        while encodedSteps < maxSteps && st[1] == 0 {
            if encodedSteps >= estimate {
                while inflight.count >= 2 { inflight.removeFirst().waitUntilCompleted() }
                if st[1] != 0 { break }
            }
            let n = min(encodedSteps < estimate ? min(8, estimate - encodedSteps) : 4, maxSteps - encodedSteps)
            let cbStep = gpu.queue.makeCommandBuffer()!
            let stepPass = Pass(cbStep, profiler: profiler)
            encodeSteps(stepPass, count: n, S: T3, firstRows: encodedSteps == 0 ? prompt.count : 1)
            stepPass.end()
            cbStep.commit()
            inflight.append(cbStep)
            encodedSteps += n
        }
        for c in inflight { c.waitUntilCompleted() }
        if let error = cb.error ?? inflight.compactMap(\.error).first { throw error }
        let end = Date()
        timing.encoder = cb.gpuEndTime - cb.gpuStartTime  // GPU time of the encoder
        timing.decoder = end.timeIntervalSince(t1) - timing.encoder
        let count = Int(st[0]) + 2
        let ids = (prompt.count..<min(count, maxLen)).map { Int(tok[$0]) }
        timing.tokens = ids.count
        timing.steps = encodedSteps
        return (detok.decode(ids), timing)
    }

    // MARK: - encoding helpers

    private enum Epi: Int32 { case store = 0, swiglu = 1, glu = 2, silu = 3, residual = 4, float = 5 }

    private func w(_ name: String) -> (MTLBuffer, Int) { (model.buffer, model.offset(name)) }

    /// Tile for the sequence matrix multiply (rows, columns, simdgroups), from timings on an M5 Pro with weights streamed
    /// from memory (gemmbench). Short clips (M ~ 65 rows) want small tiles, so more threadgroups pull weights at once.
    static func gemmTile(M: Int, N: Int, K: Int, paired: Bool) -> (Int, Int, Int) {
        switch (N, K, paired) {
        case (2304, 768, true): M <= 80 ? (32, 32, 2) : (32, 128, 4)
        case (768, 2304, false): M <= 160 ? (32, 32, 4) : (64, 32, 2)
        case (2304, 768, false), (2048, 768, false): M <= 160 ? (64, 32, 4) : (32, 128, 4)
        case (768, 768, true): M <= 80 ? (16, 32, 2) : M <= 160 ? (32, 32, 4) : (64, 32, 2)
        case (768, 768, false): M <= 80 ? (16, 32, 4) : M <= 160 ? (16, 32, 2) : (32, 64, 4)
        default: (64, 32, 4)
        }
    }

    /// Every (shape, epilogue, bias) the encoder multiplies with, for compiling pipelines up front.
    private var gemmShapes: [(N: Int, K: Int, epi: Epi, bias: Bool)] {
        let D = cfg.encoder.dim, F = cfg.encoder.ffn
        return [(256, 256, .silu, true), (D, 4096, .float, true), (F, D, .swiglu, true), (D, F, .residual, true), (3 * D, D, .store, false),
                (D, D, .residual, true), (D, D, .glu, true), (2 * cfg.decoder.dim, D, .store, false)]
    }

    private func gemm(_ pass: Pass, x: (MTLBuffer, Int), w wt: String, bias: String?, out: (MTLBuffer, Int),
                      M: Int, N: Int, K: Int, epi: Epi, scale: Float = 1) throws {
        let (tm, tn, sgs) = Engine.gemmTile(M: M, N: N, K: K, paired: epi == .swiglu || epi == .glu)
        let p = try gpu.pipeline("gemm_\(tm)x\(tn)_\(sgs)", ints: [0: epi.rawValue], bools: [1: bias != nil])
        let e = pass.begin("gemm \(epi) \(N)x\(K)")
        e.setComputePipelineState(p)
        e.setBuffer(x.0, offset: x.1, index: 0)
        e.setBuffer(model.buffer, offset: model.offset(wt), index: 1)
        if let bias { e.setBuffer(model.buffer, offset: model.offset(bias), index: 2) } else { e.setBuffer(model.buffer, offset: 0, index: 2) }
        e.setBuffer(out.0, offset: out.1, index: 3)
        var params = (Int32(M), Int32(N), Int32(K), scale)
        e.setBytes(&params, length: 16, index: 4)
        e.dispatchThreadgroups(MTLSize(width: (N + tn - 1) / tn, height: (M + tm - 1) / tm, depth: 1),
                               threadsPerThreadgroup: MTLSize(width: 32 * sgs, height: 1, depth: 1))
    }

    /// y = W x for `rows` consecutive rows of x (row stride K) into rows of y (stride N). norm: offset of the RMSNorm
    /// weight in front of this matrix (for the pipelines built with NORM). xOffset: byte offset of the first row.
    private func gemv(_ pass: Pass, _ label: String, _ w: Mat, x: MTLBuffer, xOffset: Int = 0, out: MTLBuffer, N: Int, K: Int,
                      rows: Int, norm: Int = 0) {
        let e = pass.begin(label)
        e.setComputePipelineState(rows > 1 ? w.multiRow : w.pipeline)
        e.setBuffer(packed, offset: w.q, index: 0)
        e.setBuffer(x, offset: xOffset, index: 1)
        e.setBuffer(packed, offset: w.s, index: 2)
        e.setBuffer(out, offset: 0, index: 3)
        var params = (Int32(N), Int32(K), Int32(rows), Float(1), Float(cfg.decoder.eps))
        e.setBytes(&params, length: 20, index: 4)
        e.setBuffer(state, offset: 0, index: 5)
        e.setBuffer(model.buffer, offset: norm, index: 6)
        let perGroup = 8 * (rows > 1 ? 1 : w.rowsPerSimdgroup)
        e.dispatchThreadgroups(MTLSize(width: (N + perGroup - 1) / perGroup, height: 1, depth: 1),
                               threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
    }

    private func rmsnorm(_ pass: Pass, x xin: MTLBuffer, w wt: String, y: MTLBuffer, rows: Int, D: Int, eps: Double) throws {
        let e = pass.begin("enc rmsnorm")
        e.setComputePipelineState(try gpu.pipeline("rmsnorm_rows"))
        e.setBuffer(xin, offset: 0, index: 0)
        e.setBuffer(model.buffer, offset: model.offset(wt), index: 1)
        e.setBuffer(y, offset: 0, index: 2)
        var params = (Int32(D), Float(eps))
        e.setBytes(&params, length: 8, index: 3)
        e.dispatchThreadgroups(MTLSize(width: rows, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
    }

    private func normRope(_ pass: Pass, buf: (MTLBuffer, Int), hd: Int, rows: Int, rowStride: Int, qHeads: Int,
                          kHeads: Int, qOff: Int, kOff: Int, qw: String?, kw: String, rope: Bool, eps: Double) throws {
        let p = try gpu.pipeline("qk_norm_rope\(hd)")
        let e = pass.begin("qk_norm_rope\(hd)")
        e.setComputePipelineState(p)
        e.setBuffer(buf.0, offset: buf.1, index: 0)
        e.setBuffer(model.buffer, offset: model.offset(qw ?? kw), index: 1)
        e.setBuffer(model.buffer, offset: model.offset(kw), index: 2)
        e.setBuffer(hd == 96 ? encCos : decCos, offset: 0, index: 3)
        e.setBuffer(hd == 96 ? encSin : decSin, offset: 0, index: 4)
        var params = (Int32(rowStride), Int32(qHeads), Int32(kHeads), Int32(qOff), Int32(kOff), Int32(0), Int32(rope ? 1 : 0), Float(eps))
        e.setBytes(&params, length: 32, index: 5)
        e.dispatchThreadgroups(MTLSize(width: rows, height: qHeads + kHeads, depth: 1),
                               threadsPerThreadgroup: MTLSize(width: 32, height: 1, depth: 1))
    }

    private func encodeEncoder(_ pass: Pass, samples: Int, T: Int, T1: Int, T2: Int, T3: Int) throws {
        let c = cfg.encoder, D = c.dim, F = c.ffn
        // features
        var p = try gpu.pipeline("mel_frames")
        var e = pass.begin("mel")
        e.setComputePipelineState(p)
        e.setBuffer(audioBuf, offset: 0, index: 0)
        e.setBuffer(melCos, offset: 0, index: 1)
        e.setBuffer(melSin, offset: 0, index: 2)
        e.setBuffer(model.buffer, offset: model.offset("mel.filters"), index: 3)
        e.setBuffer(melBuf, offset: 0, index: 4)
        var nt = SIMD2<Int32>(Int32(samples), Int32(T)), pg = SIMD2<Float>(Float(cfg.mel.preemphasis), Float(cfg.mel.log_guard))
        e.setBytes(&nt, length: 8, index: 5)
        e.setBytes(&pg, length: 8, index: 6)
        e.dispatchThreadgroups(MTLSize(width: (T + 7) / 8, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
        p = try gpu.pipeline("mel_stats")
        e = pass.begin("mel")
        e.setComputePipelineState(p)
        e.setBuffer(melBuf, offset: 0, index: 0)
        e.setBuffer(melStats, offset: 0, index: 1)
        var tFrames = Int32(T), normEps = Float(cfg.mel.norm_eps)
        e.setBytes(&tFrames, length: 4, index: 2)
        e.setBytes(&normEps, length: 4, index: 3)
        e.dispatchThreadgroups(MTLSize(width: 128, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
        // subsampler
        p = try gpu.pipeline("sub_conv0")
        e = pass.begin("sub_conv0")
        e.setComputePipelineState(p)
        e.setBuffer(melBuf, offset: 0, index: 0)
        e.setBuffer(model.buffer, offset: model.offset("sub.conv0.w"), index: 1)
        e.setBuffer(model.buffer, offset: model.offset("sub.conv0.b"), index: 2)
        e.setBuffer(sub0, offset: 0, index: 3)
        var d2 = SIMD2<Int32>(Int32(T), Int32(T1))
        e.setBytes(&d2, length: 8, index: 4)
        e.setBuffer(melStats, offset: 0, index: 5)
        e.dispatchThreads(MTLSize(width: 256, height: 64, depth: T1), threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))

        func dw(_ input: MTLBuffer, _ output: MTLBuffer, Ti: Int, To: Int, Fi: Int, w: String, b: String) throws {
            p = try gpu.pipeline("sub_dw")
            e = pass.begin("sub_dw")
            e.setComputePipelineState(p)
            e.setBuffer(input, offset: 0, index: 0)
            e.setBuffer(model.buffer, offset: model.offset(w), index: 1)
            e.setBuffer(model.buffer, offset: model.offset(b), index: 2)
            e.setBuffer(output, offset: 0, index: 3)
            var d3 = SIMD3<Int32>(Int32(Ti), Int32(To), Int32(Fi))
            e.setBytes(&d3, length: 16, index: 4)
            e.dispatchThreads(MTLSize(width: 256, height: Fi / 2, depth: To), threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
        }
        try dw(sub0, sub1, Ti: T1, To: T2, Fi: 64, w: "sub.dw1.w", b: "sub.dw1.b")
        try gemm(pass, x: (sub1, 0), w: "sub.pw1.w", bias: "sub.pw1.b", out: (sub1p, 0), M: T2 * 32, N: 256, K: 256, epi: .silu)
        try dw(sub1p, sub2, Ti: T2, To: T3, Fi: 32, w: "sub.dw2.w", b: "sub.dw2.b")
        try gemm(pass, x: (sub2, 0), w: "sub.pw2.w", bias: "sub.pw2.b", out: (sub2p, 0), M: T3 * 16, N: 256, K: 256, epi: .silu)
        try gemm(pass, x: (sub2p, 0), w: "sub.out.w", bias: "sub.out.b", out: (x, 0), M: T3, N: D, K: 4096, epi: .float)

        var tBytes = Int32(T3)
        for i in 0..<c.layers {
            let o = "enc.\(i)."
            // feed-forward 1 (half step)
            try rmsnorm(pass, x: x, w: o + "norm_feed_forward1", y: xn, rows: T3, D: D, eps: c.eps)
            try gemm(pass, x: (xn, 0), w: o + "ff1.gu.w", bias: o + "ff1.gu.b", out: (h, 0), M: T3, N: F, K: D, epi: .swiglu)
            try gemm(pass, x: (h, 0), w: o + "ff1.down.w", bias: o + "ff1.down.b", out: (x, 0), M: T3, N: D, K: F, epi: .residual, scale: 0.5)
            // self-attention
            try rmsnorm(pass, x: x, w: o + "norm_self_att", y: xn, rows: T3, D: D, eps: c.eps)
            try gemm(pass, x: (xn, 0), w: o + "attn.qkv.w", bias: nil, out: (qkv, 0), M: T3, N: 3 * D, K: D, epi: .store)
            try normRope(pass, buf: (qkv, 0), hd: 96, rows: T3, rowStride: 3 * D, qHeads: c.heads, kHeads: c.heads, qOff: 0, kOff: D,
                         qw: o + "attn.qn", kw: o + "attn.kn", rope: true, eps: c.eps)
            p = try gpu.pipeline("attn_enc")
            e = pass.begin("attn_enc")
            e.setComputePipelineState(p)
            e.setBuffer(qkv, offset: 0, index: 0)
            e.setBuffer(ah, offset: 0, index: 1)
            e.setBytes(&tBytes, length: 4, index: 2)
            e.dispatchThreadgroups(MTLSize(width: (T3 + 31) / 32, height: c.heads, depth: 1), threadsPerThreadgroup: MTLSize(width: 128, height: 1, depth: 1))
            try gemm(pass, x: (ah, 0), w: o + "attn.o.w", bias: o + "attn.o.b", out: (x, 0), M: T3, N: D, K: D, epi: .residual)
            // convolution module
            try rmsnorm(pass, x: x, w: o + "norm_conv", y: xn, rows: T3, D: D, eps: c.eps)
            try gemm(pass, x: (xn, 0), w: o + "conv.pw1.w", bias: o + "conv.pw1.b", out: (g, 0), M: T3, N: D, K: D, epi: .glu)
            p = try gpu.pipeline("dwconv_silu")
            e = pass.begin("dwconv_silu")
            e.setComputePipelineState(p)
            e.setBuffer(g, offset: 0, index: 0)
            e.setBuffer(model.buffer, offset: model.offset(o + "conv.dw.w"), index: 1)
            e.setBuffer(model.buffer, offset: model.offset(o + "conv.dw.b"), index: 2)
            e.setBuffer(g2, offset: 0, index: 3)
            e.setBytes(&tBytes, length: 4, index: 4)
            e.dispatchThreads(MTLSize(width: D, height: T3, depth: 1), threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
            try gemm(pass, x: (g2, 0), w: o + "conv.pw2.w", bias: o + "conv.pw2.b", out: (x, 0), M: T3, N: D, K: D, epi: .residual)
            // feed-forward 2 (half step)
            try rmsnorm(pass, x: x, w: o + "norm_feed_forward2", y: xn, rows: T3, D: D, eps: c.eps)
            try gemm(pass, x: (xn, 0), w: o + "ff2.gu.w", bias: o + "ff2.gu.b", out: (h, 0), M: T3, N: F, K: D, epi: .swiglu)
            try gemm(pass, x: (h, 0), w: o + "ff2.down.w", bias: o + "ff2.down.b", out: (x, 0), M: T3, N: D, K: F, epi: .residual, scale: 0.5)
        }
        try rmsnorm(pass, x: x, w: "enc.out_norm", y: enc, rows: T3, D: D, eps: c.eps)

        // cross-attention keys and values for every decoder layer, once per clip
        let dc = cfg.decoder, DD = dc.dim
        for i in 0..<dc.layers {
            let off = i * maxT3 * 2 * DD * 2
            try gemm(pass, x: (enc, 0), w: "dec.\(i).cross.kv.w", bias: nil, out: (crossKV, off), M: T3, N: 2 * DD, K: D, epi: .store)
            try normRope(pass, buf: (crossKV, off), hd: 128, rows: T3, rowStride: 2 * DD, qHeads: 0, kHeads: dc.heads, qOff: 0, kOff: 0,
                         qw: nil, kw: "dec.\(i).cross.kn", rope: false, eps: dc.eps)
        }
        // reset the self-attention cache is unnecessary: positions are written before they are read
    }

    /// GPU milliseconds per decoder step, for tuning: `idle` steps return at once (what a step costs in launches alone);
    /// otherwise full steps over S cross-attention keys (the end token is disabled so every step runs).
    public func stepCost(steps: Int, S: Int, idle: Bool) throws -> Double {
        let tok = tokens.contents().assumingMemoryBound(to: Int32.self)
        for i in 0..<maxLen { tok[i] = Int32(100 + i) }
        let st = state.contents().assumingMemoryBound(to: Int32.self)
        st[0] = 0; st[1] = idle ? 1 : 0; st[2] = 1; st[3] = Int32(maxLen); st[4] = -1
        let cb = gpu.queue.makeCommandBuffer()!
        let pass = Pass(cb)
        encodeSteps(pass, count: steps, S: S, firstRows: 1)
        pass.end()
        cb.commit()
        cb.waitUntilCompleted()
        return (cb.gpuEndTime - cb.gpuStartTime) * 1000 / Double(steps)
    }

    /// x = embeddings of the prompt's tokens, one row each (later steps load theirs in dec_next).
    private func encodeEmbedding(_ pass: Pass, rows: Int) {
        var M = Int32(rows)
        let e = pass.begin("dec_embed")
        e.setComputePipelineState(dec.embedRow)
        e.setBuffer(model.buffer, offset: dec.embed, index: 0)
        e.setBuffer(tokens, offset: 0, index: 1)
        e.setBuffer(xd, offset: 0, index: 2)
        e.setBuffer(state, offset: 0, index: 3)
        e.setBytes(&M, length: 4, index: 4)
        e.dispatchThreads(MTLSize(width: rows * cfg.decoder.dim, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
    }

    /// `count` decoder steps, the first feeding `firstRows` tokens (the prompt) and the rest one each. Every kernel reads
    /// the position from `state`, so the CPU needs to know nothing about where decoding has got to.
    private func encodeSteps(_ pass: Pass, count: Int, S: Int, firstRows: Int) {
        let dc = cfg.decoder, DD = dc.dim
        let qkvN = (dc.heads + 2 * dc.kv_heads) * dc.head_dim
        var sBytes = Int32(S), eps = Float(dc.eps), vocab = Int32(dc.vocab)
        let attnThreads = MTLSize(width: 1024, height: 1, depth: 1)
        for step in 0..<count {
            let rows = step == 0 ? firstRows : 1
            var M = Int32(rows)
            let heads = MTLSize(width: dc.heads, height: rows, depth: 1)
            for l in dec.layers {
                gemv(pass, "gemv qkv (norm)", l.qkv, x: xd, out: dqkv, N: qkvN, K: DD, rows: rows, norm: l.inputNorm)
                var e: MTLComputeCommandEncoder
                if rows == 1 {
                    e = pass.begin("dec_self_attn (one)")
                    e.setComputePipelineState(dec.selfAttnOne)
                } else {
                    e = pass.begin("dec_prep")
                    e.setComputePipelineState(dec.prep)
                }
                e.setBuffer(dqkv, offset: 0, index: 0)
                e.setBuffer(model.buffer, offset: l.qNorm, index: 1)
                e.setBuffer(model.buffer, offset: l.kNorm, index: 2)
                e.setBuffer(decCos, offset: 0, index: 3)
                e.setBuffer(decSin, offset: 0, index: 4)
                e.setBuffer(cacheK, offset: l.cache, index: 5)
                e.setBuffer(cacheV, offset: l.cache, index: 6)
                e.setBuffer(state, offset: 0, index: 7)
                e.setBytes(&eps, length: 4, index: 8)
                if rows == 1 {
                    e.setBuffer(dah, offset: 0, index: 9)
                    e.dispatchThreadgroups(heads, threadsPerThreadgroup: attnThreads)
                } else {
                    e.setBytes(&M, length: 4, index: 9)
                    e.dispatchThreadgroups(MTLSize(width: dc.heads + dc.kv_heads, height: rows, depth: 1),
                                           threadsPerThreadgroup: MTLSize(width: 32, height: 1, depth: 1))
                    e = pass.begin("dec_self_attn")
                    e.setComputePipelineState(dec.selfAttn)
                    e.setBuffer(dqkv, offset: 0, index: 0)
                    e.setBuffer(cacheK, offset: l.cache, index: 1)
                    e.setBuffer(cacheV, offset: l.cache, index: 2)
                    e.setBuffer(dah, offset: 0, index: 3)
                    e.setBuffer(state, offset: 0, index: 4)
                    e.setBytes(&M, length: 4, index: 5)
                    e.dispatchThreadgroups(heads, threadsPerThreadgroup: attnThreads)
                }
                gemv(pass, "gemv self.o", l.selfO, x: dah, out: xd, N: DD, K: DD, rows: rows)
                gemv(pass, "gemv cross.q (norm)", l.crossQ, x: xd, out: dq, N: DD, K: DD, rows: rows, norm: l.crossNorm)
                e = pass.begin("dec_cross_attn")
                e.setComputePipelineState(dec.crossAttn)
                e.setBuffer(dq, offset: 0, index: 0)
                e.setBuffer(model.buffer, offset: l.crossQNorm, index: 1)
                e.setBuffer(crossKV, offset: l.crossKV, index: 2)
                e.setBuffer(dah, offset: 0, index: 3)
                e.setBuffer(state, offset: 0, index: 4)
                e.setBytes(&sBytes, length: 4, index: 5)
                e.setBytes(&eps, length: 4, index: 6)
                e.dispatchThreadgroups(heads, threadsPerThreadgroup: attnThreads)
                gemv(pass, "gemv cross.o", l.crossO, x: dah, out: xd, N: DD, K: DD, rows: rows)
                gemv(pass, "gemv gate-up (norm)", l.gateUp, x: xd, out: dh, N: dc.ffn, K: DD, rows: rows, norm: l.mlpNorm)
                gemv(pass, "gemv down", l.down, x: dh, out: xd, N: DD, K: dc.ffn, rows: rows)
            }
            // only the last row's next token matters
            gemv(pass, "gemv head (norm)", dec.head, x: xd, xOffset: (rows - 1) * DD * 4, out: logits, N: dc.vocab, K: DD, rows: 1,
                 norm: dec.finalNorm)
            let e = pass.begin("dec_next")
            e.setComputePipelineState(dec.next)
            e.setBuffer(logits, offset: 0, index: 0)
            e.setBuffer(tokens, offset: 0, index: 1)
            e.setBuffer(state, offset: 0, index: 2)
            e.setBytes(&vocab, length: 4, index: 3)
            e.setBuffer(model.buffer, offset: dec.embed, index: 4)
            e.setBuffer(xd, offset: 0, index: 5)
            e.dispatchThreadgroups(MTLSize(width: 1, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 1024, height: 1, depth: 1))
        }
    }

    /// Compiles every pipeline up front so the first transcription doesn't pay for it.
    private func warmPipelines() throws {
        for shape in gemmShapes {
            for M in [64, 128, 400] {
                let (tm, tn, sgs) = Engine.gemmTile(M: M, N: shape.N, K: shape.K, paired: shape.epi == .swiglu || shape.epi == .glu)
                _ = try gpu.pipeline("gemm_\(tm)x\(tn)_\(sgs)", ints: [0: shape.epi.rawValue], bools: [1: shape.bias])
            }
        }
        for name in ["rmsnorm_rows", "qk_norm_rope96", "qk_norm_rope128", "attn_enc", "dwconv_silu", "sub_conv0", "sub_dw", "mel_frames", "mel_stats"] {
            _ = try gpu.pipeline(name)
        }
    }
}
