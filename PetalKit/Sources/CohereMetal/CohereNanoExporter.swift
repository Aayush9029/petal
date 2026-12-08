import Accelerate
import Foundation

/// Converts a downloaded `CohereLabs/cohere-transcribe-2.0-nano` Hugging Face folder (`model.safetensors`, `config.json`,
/// `processor_config.json`, `generation_config.json`, `tokenizer.json`) into the 16 KiB-aligned `weights.bin`, `index.json`,
/// and `vocab.json` format that `CohereMetal.Engine` mmaps directly into Metal GPU buffers — in pure Swift with no Python.
public enum CohereNanoExporter {
    private static let alignment = 16_384
    private static let cacheFolderName = ".metal-cache"
    private static let batchNormEps: Float = 1e-5
    private static let supportedLanguages = [
        "ar", "de", "el", "en", "es", "fr", "it", "ja", "ko", "nl", "pl", "pt", "vi", "zh",
    ]

    /// Ensures the Metal weight cache exists inside `modelDirectory` and returns its URL.
    public static func ensureExported(from modelDirectory: URL) throws -> URL {
        let cacheDir = modelDirectory.appendingPathComponent(cacheFolderName, isDirectory: true)
        if isCacheValid(at: cacheDir) {
            return cacheDir
        }

        let stagingDir = modelDirectory.appendingPathComponent(
            ".metal-cache-tmp-\(UUID().uuidString)", isDirectory: true
        )
        let fm = FileManager.default
        try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: stagingDir) }

        try export(from: modelDirectory, to: stagingDir)

        if fm.fileExists(atPath: cacheDir.path) {
            try fm.removeItem(at: cacheDir)
        }
        try fm.moveItem(at: stagingDir, to: cacheDir)
        return cacheDir
    }

    public static func isCacheValid(at cacheDir: URL) -> Bool {
        let fm = FileManager.default
        let indexURL = cacheDir.appendingPathComponent("index.json")
        let weightsURL = cacheDir.appendingPathComponent("weights.bin")
        let vocabURL = cacheDir.appendingPathComponent("vocab.json")
        guard fm.fileExists(atPath: indexURL.path),
              fm.fileExists(atPath: weightsURL.path),
              fm.fileExists(atPath: vocabURL.path)
        else { return false }
        guard let attrs = try? fm.attributesOfItem(atPath: weightsURL.path),
              let size = attrs[.size] as? Int,
              size > 0,
              size % Int(getpagesize()) == 0
        else { return false }
        return true
    }

    // MARK: - Core Export

    private static func export(from sourceDir: URL, to outDir: URL) throws {
        let config = try JSONDecoder().decode(
            HFConfig.self,
            from: Data(contentsOf: sourceDir.appendingPathComponent("config.json"))
        )
        let procConfig = try JSONDecoder().decode(
            HFProcessorConfig.self,
            from: Data(contentsOf: sourceDir.appendingPathComponent("processor_config.json"))
        )
        let genConfig = try? JSONDecoder().decode(
            HFGenerationConfig.self,
            from: Data(contentsOf: sourceDir.appendingPathComponent("generation_config.json"))
        )
        let safetensors = try SafetensorsFile(url: sourceDir.appendingPathComponent("model.safetensors"))

        let weightsURL = outDir.appendingPathComponent("weights.bin")
        FileManager.default.createFile(atPath: weightsURL.path, contents: nil)
        let writer = try FileHandle(forWritingTo: weightsURL)
        defer { try? writer.close() }

        var entries: [String: ExportIndex.Entry] = [:]
        var offset = 0

        func writeAligned(_ name: String, data: Data, shape: [Int], dtype: String) throws {
            let pad = (alignment - (offset % alignment)) % alignment
            if pad > 0 {
                try writer.write(contentsOf: Data(count: pad))
                offset += pad
            }
            entries[name] = ExportIndex.Entry(offset: offset, shape: shape, dtype: dtype)
            try writer.write(contentsOf: data)
            offset += data.count
        }

        func putF32(_ name: String, _ values: [Float], shape: [Int]) throws {
            let data = values.withUnsafeBufferPointer { Data(buffer: $0) }
            try writeAligned(name, data: data, shape: shape, dtype: "f32")
        }

        func putF16(_ name: String, _ values: [Float], shape: [Int]) throws {
            let data = try floatsToF16Data(values, name: name)
            try writeAligned(name, data: data, shape: shape, dtype: "f16")
        }

        let fe = procConfig.feature_extractor
        let encCfg = config.encoder_config
        let decCfg = config.decoder_config

        // 1. Mel front end (fp32 tables matching CohereAsrFeatureExtractor)
        let melFilters = slaneyMelFilter(
            sampleRate: fe.sampling_rate,
            nFFT: fe.n_fft,
            nMels: fe.feature_size,
            fMin: 0,
            fMax: Float(fe.sampling_rate) / 2
        )
        try putF32("mel.filters", melFilters, shape: [fe.feature_size, fe.n_fft / 2 + 1])

        let hann = symmetricHannWindow(length: fe.win_length)
        try putF32("mel.window", hann, shape: [fe.win_length])

        // 2. Subsampler
        let sp = "encoder.pre_encode."
        try putF32("sub.conv0.w", try safetensors.readF32(sp + "conv.0.weight"), shape: [256, 9])
        try putF32("sub.conv0.b", try safetensors.readF32(sp + "conv.0.bias"), shape: [256])
        try putF32("sub.dw1.w", try safetensors.readF32(sp + "conv.2.weight"), shape: [256, 9])
        try putF32("sub.dw1.b", try safetensors.readF32(sp + "conv.2.bias"), shape: [256])
        try putF16("sub.pw1.w", try safetensors.readF32(sp + "conv.3.weight"), shape: [256, 256])
        try putF32("sub.pw1.b", try safetensors.readF32(sp + "conv.3.bias"), shape: [256])
        try putF32("sub.dw2.w", try safetensors.readF32(sp + "conv.5.weight"), shape: [256, 9])
        try putF32("sub.dw2.b", try safetensors.readF32(sp + "conv.5.bias"), shape: [256])
        try putF16("sub.pw2.w", try safetensors.readF32(sp + "conv.6.weight"), shape: [256, 256])
        try putF32("sub.pw2.b", try safetensors.readF32(sp + "conv.6.bias"), shape: [256])

        // Reorder [D, 256, 16] -> [D, 16, 256] so columns are bin * 256 + channel.
        let subOutRaw = try safetensors.readF32(sp + "out.weight")
        let encDim = encCfg.hidden_size
        var subOutPerm = [Float](repeating: 0, count: encDim * 4096)
        for r in 0 ..< encDim {
            let rowBase = r * 4096
            for c in 0 ..< 256 {
                let srcBase = rowBase + c * 16
                for b in 0 ..< 16 {
                    subOutPerm[rowBase + b * 256 + c] = subOutRaw[srcBase + b]
                }
            }
        }
        try putF16("sub.out.w", subOutPerm, shape: [encDim, 4096])
        try putF32("sub.out.b", try safetensors.readF32(sp + "out.bias"), shape: [encDim])

        // 3. Encoder blocks
        let encFfn = encCfg.intermediate_size
        let encHeadDim = encDim / encCfg.num_attention_heads
        let convK = encCfg.conv_kernel_size
        for i in 0 ..< encCfg.num_hidden_layers {
            let p = "encoder.layers.\(i)."
            let o = "enc.\(i)."

            for (ff, short) in [("feed_forward1", "ff1"), ("feed_forward2", "ff2")] {
                let gw = try safetensors.readF32(p + ff + ".gate_proj.weight")
                let uw = try safetensors.readF32(p + ff + ".up_proj.weight")
                try putF16(o + short + ".gu.w", gw + uw, shape: [2 * encFfn, encDim])

                let gb = try safetensors.readF32(p + ff + ".gate_proj.bias")
                let ub = try safetensors.readF32(p + ff + ".up_proj.bias")
                try putF32(o + short + ".gu.b", gb + ub, shape: [2 * encFfn])

                try putF16(o + short + ".down.w", try safetensors.readF32(p + ff + ".down_proj.weight"), shape: [encDim, encFfn])
                try putF32(o + short + ".down.b", try safetensors.readF32(p + ff + ".down_proj.bias"), shape: [encDim])
            }

            let a = p + "self_attn."
            let qw = try safetensors.readF32(a + "linear_q.weight")
            let kw = try safetensors.readF32(a + "linear_k.weight")
            let vw = try safetensors.readF32(a + "linear_v.weight")
            try putF16(o + "attn.qkv.w", qw + kw + vw, shape: [3 * encDim, encDim])
            try putF16(o + "attn.o.w", try safetensors.readF32(a + "linear_out.weight"), shape: [encDim, encDim])
            try putF32(o + "attn.o.b", try safetensors.readF32(a + "linear_out.bias"), shape: [encDim])
            try putF32(o + "attn.qn", try safetensors.readF32(a + "q_norm.weight"), shape: [encHeadDim])
            try putF32(o + "attn.kn", try safetensors.readF32(a + "k_norm.weight"), shape: [encHeadDim])

            let c = p + "conv."
            try putF16(o + "conv.pw1.w", try safetensors.readF32(c + "pointwise_conv1.weight"), shape: [2 * encDim, encDim])
            try putF32(o + "conv.pw1.b", try safetensors.readF32(c + "pointwise_conv1.bias"), shape: [2 * encDim])

            // Fold BatchNorm (eval) into depthwise conv.
            let bnW = try safetensors.readF32(c + "batch_norm.weight")
            let bnB = try safetensors.readF32(c + "batch_norm.bias")
            let bnMean = try safetensors.readF32(c + "batch_norm.running_mean")
            let bnVar = try safetensors.readF32(c + "batch_norm.running_var")
            var dwW = try safetensors.readF32(c + "depthwise_conv.weight")
            var dwB = try safetensors.readF32(c + "depthwise_conv.bias")
            for ch in 0 ..< encDim {
                let scale = bnW[ch] / sqrt(bnVar[ch] + batchNormEps)
                let base = ch * convK
                for k in 0 ..< convK {
                    dwW[base + k] *= scale
                }
                dwB[ch] = (dwB[ch] - bnMean[ch]) * scale + bnB[ch]
            }
            try putF32(o + "conv.dw.w", dwW, shape: [encDim, convK])
            try putF32(o + "conv.dw.b", dwB, shape: [encDim])

            try putF16(o + "conv.pw2.w", try safetensors.readF32(c + "pointwise_conv2.weight"), shape: [encDim, encDim])
            try putF32(o + "conv.pw2.b", try safetensors.readF32(c + "pointwise_conv2.bias"), shape: [encDim])

            for n in ["norm_feed_forward1", "norm_self_att", "norm_conv", "norm_feed_forward2"] {
                try putF32(o + n, try safetensors.readF32(p + n + ".weight"), shape: [encDim])
            }
        }
        try putF32("enc.out_norm", try safetensors.readF32("encoder.final_norm.weight"), shape: [encDim])

        // 4. Decoder
        let decDim = decCfg.hidden_size
        let decFfn = decCfg.intermediate_size
        let decHeadDim = decCfg.head_dim
        let qDim = decCfg.num_attention_heads * decHeadDim
        let kvDim = decCfg.num_key_value_heads * decHeadDim
        let bridge = try safetensors.readF32("transf_decoder._decoder.encoder_bridge.weight") // [decDim, encDim]
        let embed = try safetensors.readF32("transf_decoder._decoder.embedding.token_embedding.weight")
        try putF16("dec.embed", embed, shape: [decCfg.vocab_size, decDim])

        for i in 0 ..< decCfg.num_hidden_layers {
            let p = "transf_decoder._decoder.layers.\(i)."
            let o = "dec.\(i)."

            let sa = p + "self_attention."
            let sq = try safetensors.readF32(sa + "q_proj.weight")
            let sk = try safetensors.readF32(sa + "k_proj.weight")
            let sv = try safetensors.readF32(sa + "v_proj.weight")
            try putF16(o + "self.qkv.w", sq + sk + sv, shape: [qDim + 2 * kvDim, decDim])
            try putF16(o + "self.o.w", try safetensors.readF32(sa + "o_proj.weight"), shape: [decDim, qDim])
            try putF32(o + "self.qn", try safetensors.readF32(sa + "q_norm.weight"), shape: [decHeadDim])
            try putF32(o + "self.kn", try safetensors.readF32(sa + "k_norm.weight"), shape: [decHeadDim])

            let ca = p + "cross_attention."
            try putF16(o + "cross.q.w", try safetensors.readF32(ca + "q_proj.weight"), shape: [qDim, decDim])
            let ck = try safetensors.readF32(ca + "k_proj.weight") // [qDim, decDim]
            let cv = try safetensors.readF32(ca + "v_proj.weight") // [qDim, decDim]
            let ckBridge = matmul(ck, m: qDim, k: decDim, bridge, n: encDim)
            let cvBridge = matmul(cv, m: qDim, k: decDim, bridge, n: encDim)
            try putF16(o + "cross.kv.w", ckBridge + cvBridge, shape: [2 * qDim, encDim])
            try putF16(o + "cross.o.w", try safetensors.readF32(ca + "o_proj.weight"), shape: [decDim, qDim])
            try putF32(o + "cross.qn", try safetensors.readF32(ca + "q_norm.weight"), shape: [decHeadDim])
            try putF32(o + "cross.kn", try safetensors.readF32(ca + "k_norm.weight"), shape: [decHeadDim])

            let mg = try safetensors.readF32(p + "ffn.gate_proj.weight")
            let mu = try safetensors.readF32(p + "ffn.up_proj.weight")
            try putF16(o + "mlp.gu.w", mg + mu, shape: [2 * decFfn, decDim])
            try putF16(o + "mlp.down.w", try safetensors.readF32(p + "ffn.down_proj.weight"), shape: [decDim, decFfn])

            try putF32(o + "input_layernorm", try safetensors.readF32(p + "self_norm.weight"), shape: [decDim])
            try putF32(o + "post_attention_layernorm", try safetensors.readF32(p + "cross_norm.weight"), shape: [decDim])
            try putF32(o + "final_layernorm", try safetensors.readF32(p + "ffn_norm.weight"), shape: [decDim])
        }
        try putF32("dec.norm", try safetensors.readF32("transf_decoder._decoder.final_norm.weight"), shape: [decDim])

        // Trailing page alignment so mmap length is a multiple of getpagesize().
        let tailPad = (alignment - (offset % alignment)) % alignment
        if tailPad > 0 {
            try writer.write(contentsOf: Data(count: tailPad))
            offset += tailPad
        }

        // 5. Vocabulary & Prompts from tokenizer.json
        let (pieces, special, pieceToId) = try parseTokenizer(
            url: sourceDir.appendingPathComponent("tokenizer.json"),
            vocabSize: decCfg.vocab_size
        )

        func tokenID(_ piece: String) throws -> Int {
            guard let id = pieceToId[piece] else {
                throw EngineError.badModel("missing tokenizer token \(piece)")
            }
            return id
        }

        let wordBoundary = try tokenID("\u{2581}")
        let startOfContext = try tokenID("<|startofcontext|>")
        let startOfTranscript = try tokenID("<|startoftranscript|>")
        let pnc = try tokenID("<|pnc|>")
        let unklang = try tokenID("<|unklang|>")

        var prompts: [String: [Int]] = [:]
        for mode in ["verbatim", "clean"] {
            let modeID = try tokenID("<|\(mode)|>")
            let enID = try tokenID("<|en|>")
            prompts[mode] = [wordBoundary, startOfContext, startOfTranscript, pnc, modeID, enID]
            prompts["\(mode):auto"] = [wordBoundary, startOfContext, startOfTranscript, pnc, modeID, unklang]
            for lang in supportedLanguages {
                if let langID = pieceToId["<|\(lang)|>"] {
                    prompts["\(mode):\(lang)"] = [wordBoundary, startOfContext, startOfTranscript, pnc, modeID, langID]
                }
            }
        }

        // 6. Write index.json & vocab.json
        let exportConfig = ExportIndex.Config(
            model: "CohereLabs/cohere-transcribe-2.0-nano",
            mel: .init(
                n_fft: fe.n_fft,
                hop: fe.hop_length,
                win: fe.win_length,
                bins: fe.feature_size,
                preemphasis: fe.preemphasis,
                log_guard: pow(2.0, -24.0),
                norm_eps: 1e-5,
                max_clip_s: fe.max_audio_clip_s,
                overlap_s: fe.overlap_chunk_second,
                min_energy_window: fe.min_energy_window_samples ?? 1600
            ),
            encoder: .init(
                layers: encCfg.num_hidden_layers,
                dim: encCfg.hidden_size,
                heads: encCfg.num_attention_heads,
                ffn: encCfg.intermediate_size,
                conv_kernel: encCfg.conv_kernel_size,
                eps: encCfg.rms_norm_eps,
                rope_theta: encCfg.rope_parameters.rope_theta
            ),
            decoder: .init(
                layers: decCfg.num_hidden_layers,
                dim: decCfg.hidden_size,
                heads: decCfg.num_attention_heads,
                kv_heads: decCfg.num_key_value_heads,
                head_dim: decCfg.head_dim,
                ffn: decCfg.intermediate_size,
                vocab: decCfg.vocab_size,
                max_positions: decCfg.max_position_embeddings,
                eps: decCfg.rms_norm_eps,
                rope_theta: decCfg.rope_parameters.rope_theta
            ),
            eos: config.eos_token_id,
            max_length: genConfig?.max_length ?? 512,
            prompts: prompts
        )

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(ExportIndex(config: exportConfig, tensors: entries))
            .write(to: outDir.appendingPathComponent("index.json"), options: .atomic)
        try encoder.encode(ExportVocab(pieces: pieces, special: special))
            .write(to: outDir.appendingPathComponent("vocab.json"), options: .atomic)
    }

    // MARK: - Math Helpers

    private static func matmul(_ a: [Float], m: Int, k: Int, _ b: [Float], n: Int) -> [Float] {
        var c = [Float](repeating: 0, count: m * n)
        cblas_sgemm(
            CblasRowMajor, CblasNoTrans, CblasNoTrans,
            Int32(m), Int32(n), Int32(k),
            1.0, a, Int32(k),
            b, Int32(n),
            0.0, &c, Int32(n)
        )
        return c
    }

    private static func floatsToF16Data(_ floats: [Float], name: String) throws -> Data {
        let count = floats.count
        var out = [UInt16](repeating: 0, count: count)
        var srcCopy = floats
        srcCopy.withUnsafeMutableBufferPointer { srcBuf in
            out.withUnsafeMutableBufferPointer { dstBuf in
                var srcV = vImage_Buffer(
                    data: srcBuf.baseAddress!, height: 1, width: vImagePixelCount(count),
                    rowBytes: count * MemoryLayout<Float>.size
                )
                var dstV = vImage_Buffer(
                    data: dstBuf.baseAddress!, height: 1, width: vImagePixelCount(count),
                    rowBytes: count * MemoryLayout<UInt16>.size
                )
                _ = vImageConvert_PlanarFtoPlanar16F(&srcV, &dstV, 0)
            }
        }
        // Verify no value overflowed to FP16 inf/nan (exponent == 0x1F).
        for bits in out where (bits & 0x7C00) == 0x7C00 {
            throw EngineError.badModel("\(name) overflows fp16")
        }
        return out.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    private static func symmetricHannWindow(length: Int) -> [Float] {
        guard length > 1 else { return [Float](repeating: 1, count: length) }
        let denom = Double(length - 1)
        return (0 ..< length).map { n in
            Float(0.5 * (1.0 - cos(2.0 * Double.pi * Double(n) / denom)))
        }
    }

    private static func slaneyMelFilter(
        sampleRate: Int, nFFT: Int, nMels: Int, fMin: Float, fMax: Float
    ) -> [Float] {
        let nBins = nFFT / 2 + 1
        let fftFreqs = (0 ..< nBins).map { Double(sampleRate) * Double($0) / Double(nFFT) }
        let minLogHz = 1000.0
        let fSp = 200.0 / 3.0
        let minLogMel = minLogHz / fSp
        let logStep = log(6.4) / 27.0

        func hzToMel(_ hz: Double) -> Double {
            hz >= minLogHz ? minLogMel + log(hz / minLogHz) / logStep : hz / fSp
        }
        func melToHz(_ mel: Double) -> Double {
            mel >= minLogMel ? minLogHz * exp(logStep * (mel - minLogMel)) : fSp * mel
        }

        let melMin = hzToMel(Double(fMin))
        let melMax = hzToMel(Double(fMax))
        let step = (melMax - melMin) / Double(nMels + 1)
        let hzPoints = (0 ..< (nMels + 2)).map { melToHz(melMin + Double($0) * step) }

        var fb = [Float](repeating: 0, count: nMels * nBins)
        for m in 0 ..< nMels {
            let lower = hzPoints[m]
            let center = hzPoints[m + 1]
            let upper = hzPoints[m + 2]
            let leftDen = max(center - lower, 1e-10)
            let rightDen = max(upper - center, 1e-10)
            let enorm = 2.0 / max(upper - lower, 1e-10)
            for k in 0 ..< nBins {
                let f = fftFreqs[k]
                if f < lower || f > upper { continue }
                let w = (f <= center) ? (f - lower) / leftDen : (upper - f) / rightDen
                fb[m * nBins + k] = Float(w * enorm)
            }
        }
        return fb
    }

    // MARK: - Tokenizer Parsing

    private static func parseTokenizer(url: URL, vocabSize: Int) throws -> ([String], [Int], [String: Int]) {
        let data = try Data(contentsOf: url)
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let model = root["model"] as? [String: Any],
              let vocabDict = model["vocab"] as? [String: Int]
        else {
            throw EngineError.badModel("Invalid tokenizer.json")
        }

        var pieces = [String](repeating: "", count: vocabSize)
        var pieceToId = vocabDict
        for (piece, id) in vocabDict where id >= 0 && id < vocabSize {
            pieces[id] = piece
        }

        var special = Set<Int>()
        if let added = root["added_tokens"] as? [[String: Any]] {
            for entry in added {
                if let id = entry["id"] as? Int, let content = entry["content"] as? String {
                    if id >= 0 && id < vocabSize { pieces[id] = content }
                    pieceToId[content] = id
                    special.insert(id)
                }
            }
        }
        return (pieces, special.sorted(), pieceToId)
    }

    // MARK: - Safetensors Reader

    private final class SafetensorsFile {
        struct TensorMeta: Decodable {
            let dtype: String
            let shape: [Int]
            let data_offsets: [Int]
        }

        private let mapping: UnsafeMutableRawPointer
        private let mappedLength: Int
        private let dataStart: Int
        private let tensors: [String: TensorMeta]

        init(url: URL) throws {
            let fd = open(url.path, O_RDONLY)
            guard fd >= 0 else { throw EngineError.missingModel(url.path) }
            defer { close(fd) }
            var st = stat()
            fstat(fd, &st)
            let length = Int(st.st_size)
            guard length > 8 else { throw EngineError.badModel("safetensors file too small") }
            guard let ptr = mmap(nil, length, PROT_READ, MAP_PRIVATE, fd, 0), ptr != MAP_FAILED else {
                throw EngineError.badModel("mmap failed for safetensors")
            }
            mapping = ptr
            mappedLength = length

            var headerLen: UInt64 = 0
            memcpy(&headerLen, ptr, 8)
            let hLen = Int(UInt64(littleEndian: headerLen))
            guard 8 + hLen <= length else {
                munmap(ptr, length)
                throw EngineError.badModel("invalid safetensors header length")
            }
            dataStart = 8 + hLen

            let headerData = Data(bytesNoCopy: ptr.advanced(by: 8), count: hLen, deallocator: .none)
            guard let rawDict = try JSONSerialization.jsonObject(with: headerData) as? [String: Any] else {
                munmap(ptr, length)
                throw EngineError.badModel("invalid safetensors header JSON")
            }
            var parsed: [String: TensorMeta] = [:]
            parsed.reserveCapacity(rawDict.count)
            for (k, v) in rawDict where k != "__metadata__" {
                if let d = v as? [String: Any],
                   let dtype = d["dtype"] as? String,
                   let shape = d["shape"] as? [Int],
                   let offsets = d["data_offsets"] as? [Int],
                   offsets.count == 2 {
                    parsed[k] = TensorMeta(dtype: dtype, shape: shape, data_offsets: offsets)
                }
            }
            tensors = parsed
        }

        deinit { munmap(mapping, mappedLength) }

        func readF32(_ name: String) throws -> [Float] {
            guard let meta = tensors[name] else {
                throw EngineError.badModel("missing tensor \(name) in model.safetensors")
            }
            let start = dataStart + meta.data_offsets[0]
            let end = dataStart + meta.data_offsets[1]
            let byteCount = end - start
            guard start >= dataStart, end <= mappedLength, byteCount >= 0 else {
                throw EngineError.badModel("out-of-bounds tensor \(name)")
            }
            let base = mapping.advanced(by: start)
            switch meta.dtype {
            case "BF16":
                let count = byteCount / 2
                let src = base.assumingMemoryBound(to: UInt16.self)
                var out = [Float](repeating: 0, count: count)
                out.withUnsafeMutableBufferPointer { dst in
                    for i in 0 ..< count {
                        dst[i] = Float(bitPattern: UInt32(src[i]) << 16)
                    }
                }
                return out
            case "F32":
                let count = byteCount / 4
                var out = [Float](repeating: 0, count: count)
                _ = out.withUnsafeMutableBytes { memcpy($0.baseAddress!, base, byteCount) }
                return out
            case "F16":
                let count = byteCount / 2
                var out = [Float](repeating: 0, count: count)
                out.withUnsafeMutableBufferPointer { dst in
                    var srcV = vImage_Buffer(
                        data: UnsafeMutableRawPointer(mutating: base), height: 1,
                        width: vImagePixelCount(count), rowBytes: count * 2
                    )
                    var dstV = vImage_Buffer(
                        data: dst.baseAddress!, height: 1,
                        width: vImagePixelCount(count), rowBytes: count * 4
                    )
                    _ = vImageConvert_Planar16FtoPlanarF(&srcV, &dstV, 0)
                }
                return out
            default:
                throw EngineError.badModel("unsupported dtype \(meta.dtype) for \(name)")
            }
        }
    }

    // MARK: - JSON Schemas

    private struct HFConfig: Decodable {
        struct Rope: Decodable { let rope_theta: Double }
        struct Encoder: Decodable {
            let hidden_size, num_hidden_layers, num_attention_heads, intermediate_size, conv_kernel_size: Int
            let rms_norm_eps: Double
            let rope_parameters: Rope
        }
        struct Decoder: Decodable {
            let vocab_size, hidden_size, num_hidden_layers, num_attention_heads, num_key_value_heads, head_dim: Int
            let intermediate_size, max_position_embeddings: Int
            let rms_norm_eps: Double
            let rope_parameters: Rope
        }
        let encoder_config: Encoder
        let decoder_config: Decoder
        let eos_token_id: Int
    }

    private struct HFProcessorConfig: Decodable {
        struct FeatureExtractor: Decodable {
            let feature_size, sampling_rate, n_fft, win_length, hop_length: Int
            let preemphasis, max_audio_clip_s, overlap_chunk_second: Double
            let min_energy_window_samples: Int?
        }
        let feature_extractor: FeatureExtractor
    }

    private struct HFGenerationConfig: Decodable {
        let max_length: Int?
    }

    private struct ExportIndex: Encodable {
        struct Config: Encodable {
            struct Mel: Encodable {
                let n_fft, hop, win, bins: Int
                let preemphasis, log_guard, norm_eps, max_clip_s, overlap_s: Double
                let min_energy_window: Int
            }
            struct Encoder: Encodable {
                let layers, dim, heads, ffn, conv_kernel: Int
                let eps, rope_theta: Double
            }
            struct Decoder: Encodable {
                let layers, dim, heads, kv_heads, head_dim, ffn, vocab, max_positions: Int
                let eps, rope_theta: Double
            }
            let model: String
            let mel: Mel
            let encoder: Encoder
            let decoder: Decoder
            let eos: Int
            let max_length: Int
            let prompts: [String: [Int]]
        }
        struct Entry: Encodable {
            let offset: Int
            let shape: [Int]
            let dtype: String
        }
        let config: Config
        let tensors: [String: Entry]
    }

    private struct ExportVocab: Encodable {
        let pieces: [String]
        let special: [Int]
    }
}
