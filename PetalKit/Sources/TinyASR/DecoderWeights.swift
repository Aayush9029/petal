import Accelerate
import CryptoKit
import Foundation

enum DecoderProjection {
    case transposed([Float], bias: [Float]?, rows: vDSP_Length)
    #if arch(arm64)
    case graph(BNNSGraph.Context, inputFirst: Bool, rows: Int)
    #endif

    init(_ matrix: [Float], bias: [Float]? = nil, useHalfPrecision: Bool = false) {
        let rows = matrix.count / 512
        #if arch(arm64)
        if #available(macOS 26, iOS 26, *), useHalfPrecision,
            let context = try? Self.compile(matrix, bias: bias, rows: rows), context.argumentCount() == 2
        {
            let input = context.argumentPosition(argument: "input")
            if input == 0 || input == 1 {
                self = .graph(context, inputFirst: input == 0, rows: rows)
                return
            }
        }
        #endif

        // Store output channels contiguously for repeated single-row products.
        let weights = [Float](unsafeUninitializedCapacity: matrix.count) { output, initialized in
            vDSP_mtrans(matrix, 1, output.baseAddress!, 1, 512, vDSP_Length(rows))
            initialized = matrix.count
        }
        self = .transposed(weights, bias: bias, rows: vDSP_Length(rows))
    }

    #if arch(arm64)
    @available(macOS 26, iOS 26, *)
    private static func compile(_ matrix: [Float], bias: [Float]?, rows: Int) throws -> BNNSGraph.Context {
        try BNNSGraph.makeContext(options: .init(useSingleThread: true)) { builder in
            let x = builder.argument(name: "input", dataType: Float.self, shape: [1, 512]).cast(to: Float16.self)
            let weights = builder.constant(values: matrix.map(Float16.init), shape: [rows, 512])
            if let bias {
                let b = builder.constant(values: bias.map(Float16.init), shape: [rows])
                return [x.matmul(other: weights, transposeOther: true, bias: b).cast(to: Float.self)]
            }
            return [x.matmul(other: weights, transposeOther: true).cast(to: Float.self)]
        }
    }
    #endif

    func apply(_ input: UnsafeMutablePointer<Float>, into output: UnsafeMutablePointer<Float>) throws {
        switch self {
        case let .transposed(weights, bias, rows):
            vDSP_mmul(input, 1, weights, 1, output, 1, 1, rows, 512)
            if let bias { vDSP_vadd(output, 1, bias, 1, output, 1, rows) }
        #if arch(arm64)
        case let .graph(context, inputFirst, rows):
            let x = UnsafeMutableBufferPointer(start: input, count: 512)
            let y = UnsafeMutableBufferPointer(start: output, count: rows)
            try context.executeFunction(arguments: inputFirst ? [x, y] : [y, x])
        #endif
        }
    }
}

struct TinyASRDecoderWeights {
    struct TDT {
        let input: DecoderProjection
        let recurrent: DecoderProjection
        let hidden: DecoderProjection
        let durations: DecoderProjection
    }

    let tdt: TDT?
    let convolution: [Float]
    let projection: DecoderProjection
    let tokenBlocks: [DecoderProjection]

    private static func vocabulary(_ matrix: [Float], _ bias: [Float], useHalfPrecision: Bool = false) -> [DecoderProjection] {
        // All languages use the 32 controls and 1,024 English tokens, followed by their own 1,024 tokens.
        (0..<((bias.count - 32) / 1_024)).map { index in
            let first = index == 0 ? 0 : 32 + index * 1_024
            let last = 32 + (index + 1) * 1_024
            return DecoderProjection(
                Array(matrix[first * 512..<last * 512]), bias: Array(bias[first..<last]), useHalfPrecision: useHalfPrecision)
        }
    }

    #if arch(arm64)
    init(model: TZFFile) {
        // The recurrent pack benefits from prepacked half-precision products. RNN-T keeps FP32 for accuracy.
        let timed = model.pack == .enRuUk
        convolution = model.f32("decoder.conv.weight")
        projection = DecoderProjection(
            model.f32("joiner.decoder_proj.weight"), bias: model.f32("joiner.decoder_proj.bias"), useHalfPrecision: timed)
        tokenBlocks = Self.vocabulary(
            model.f32("joiner.output_linear.weight"), model.f32("joiner.output_linear.bias"), useHalfPrecision: timed)
        if timed {
            tdt = TDT(
                input: DecoderProjection(
                    model.f32("decoder.lstm.weight_ih_l0"),
                    bias: vDSP.add(model.f32("decoder.lstm.bias_hh_l0"), model.f32("decoder.lstm.bias_ih_l0")),
                    useHalfPrecision: true
                ),
                recurrent: DecoderProjection(model.f32("decoder.lstm.weight_hh_l0"), useHalfPrecision: true),
                hidden: DecoderProjection(
                    vDSP.multiply(model.f32("decoder.lstm_gate_m.g")[0], model.f32("decoder.lstm_proj.weight")), useHalfPrecision: true),
                durations: DecoderProjection(model.f32("joiner.duration_linear.weight"), bias: model.f32("joiner.duration_linear.bias"))
            )
        } else {
            tdt = nil
        }
    }
    #endif

    init(folder: URL) throws {
        let model = folder.appending(path: TinyASRPack.prefix + "decoder.mlmodelc")
        let weights = try Data(contentsOf: model.appending(path: "weights/weight.bin"), options: .mappedIfSafe)
        // The offsets below are BLOBFILE records in the pinned MIL graph. Reject any other layout.
        let digest = SHA256.hash(data: weights).map { String(format: "%02x", $0) }.joined()
        guard digest == "2117f6a73584640ca53f746e28920b52f1207e7d611c2f409ab7b1f1f30267d7" else {
            throw TinyASRError.invalidModel("decoder weights")
        }
        func floats(_ record: Int, _ count: Int) -> [Float] {
            weights.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
                let start = (record + 64) / 4
                return Array(bytes.bindMemory(to: Float.self)[start..<(start + count)])
            }
        }
        func matrix(_ record: Int, rows: Int) throws -> [Float] {
            try weights.float16Values(offset: record + 64, count: rows * 512)
        }

        convolution = floats(64, 4_096)
        projection = try DecoderProjection(matrix(4_756_032, rows: 512), bias: floats(24_768, 512))
        tokenBlocks = try Self.vocabulary(matrix(5_303_168, rows: 3_104), floats(5_280_384, 3_104))
        let mil = try String(contentsOf: model.appending(path: "model.mil"), encoding: .utf8)
        guard let line = mil.split(separator: "\n").first(where: { $0.contains(" dur_lin_bias = const()") }),
            let start = line.range(of: ">([")?.upperBound,
            let end = line[start...].firstIndex(of: "]")
        else { throw TinyASRError.invalidModel("duration bias") }
        let durationBias = line[start..<end].split(separator: ",").compactMap { Float($0.trimmingCharacters(in: .whitespaces)) }
        guard durationBias.count == 5, durationBias.allSatisfy(\.isFinite) else {
            throw TinyASRError.invalidModel("duration bias")
        }
        tdt = try TDT(
            input: DecoderProjection(
                matrix(26_880, rows: 2_048), bias: vDSP.add(floats(16_512, 2_048), floats(2_124_096, 2_048))
            ),
            recurrent: DecoderProjection(matrix(2_132_352, rows: 2_048)),
            hidden: DecoderProjection(matrix(4_231_680, rows: 512), bias: floats(4_229_568, 512)),
            durations: DecoderProjection(floats(5_292_864, 5 * 512), bias: durationBias)
        )
    }
}

extension Data {
    func float16Values(offset: Int, count: Int) throws -> [Float] {
        guard offset >= 0, count > 0, offset <= self.count, count <= (self.count - offset) / 2 else {
            throw TinyASRError.invalidModel("16-bit weights")
        }
        var values = [Float](repeating: 0, count: count)
        let result = withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            values.withUnsafeMutableBytes { (output: UnsafeMutableRawBufferPointer) in
                var source = vImage_Buffer(
                    data: UnsafeMutableRawPointer(mutating: bytes.baseAddress?.advanced(by: offset)),
                    height: 1, width: vImagePixelCount(count), rowBytes: count * 2
                )
                var destination = vImage_Buffer(
                    data: output.baseAddress, height: 1, width: vImagePixelCount(count), rowBytes: output.count
                )
                return vImageConvert_Planar16FtoPlanarF(&source, &destination, 0)
            }
        }
        guard result == kvImageNoError else { throw TinyASRError.invalidModel("16-bit weights") }
        return values
    }
}
