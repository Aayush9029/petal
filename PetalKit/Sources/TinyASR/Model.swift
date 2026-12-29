import CryptoKit
import Foundation
import Metal

public enum TinyASRPack: Sendable, CaseIterable {
    case enRuUk
    case enEsItPt
    case coreML

    static let prefix = "tinyasr_en-ru-uk_"

    public static let supportsMetal: Bool = {
        #if arch(arm64) && !targetEnvironment(simulator)
        if #available(macOS 26, iOS 26, *) {
            return MTLCreateSystemDefaultDevice()?.supportsFamily(.apple7) == true
        }
        #endif
        return false
    }()

    public static let recommended: Self = supportsMetal ? .enRuUk : .coreML

    public var languages: [String] {
        switch self {
        case .enRuUk, .coreML: ["en", "ru", "uk"]
        case .enEsItPt: ["en", "es", "it", "pt"]
        }
    }

    public var repository: String {
        switch self {
        case .enRuUk, .enEsItPt: "TelegramMessenger/TinyASR"
        case .coreML: "bitsbyteslab/TinyASR-CoreML"
        }
    }

    public var revision: String {
        switch self {
        case .enRuUk, .enEsItPt: "0b8ad96c026b90e3d47e20fa2b3d7b0c87a68239"
        case .coreML: "0c19c93ec53078ad36c32a134da05119be22f238"
        }
    }

    public var subfolder: String {
        switch self {
        case .enRuUk, .enEsItPt: "models"
        case .coreML: "fp16-w8-fp16/en-ru-uk"
        }
    }

    var archive: String { languages.joined(separator: "-") + ".tzf.gz" }

    public var files: Set<String> {
        switch self {
        case .enRuUk, .enEsItPt: [archive]
        case .coreML: Self.coreMLFiles
        }
    }

    private static let coreMLFiles: Set<String> = {
        var names: Set<String> = [prefix + "embed.npz", prefix + "metadata.json"]
        for part in ["enc_p1", "enc_p2", "enc_p3", "decoder"] {
            let folder = prefix + part + ".mlmodelc/"
            for path in ["coremldata.bin", "analytics/coremldata.bin", "metadata.json", "model.mil", "weights/weight.bin"] {
                names.insert(folder + path)
            }
        }
        return names
    }()
}

enum TinyASRError: LocalizedError, Equatable {
    case invalidModel(String)
    case unsupportedLanguage(String)
    case invalidAudio
    case metalUnavailable
    case inferenceFailed

    var errorDescription: String? {
        switch self {
        case let .invalidModel(part):
            "TinyASR couldn’t load its \(part). Download the model again."
        case let .unsupportedLanguage(code):
            "TinyASR doesn’t support the language “\(code)”."
        case .metalUnavailable:
            "TinyASR needs a device that supports Metal 4 for this model."
        case .inferenceFailed:
            "TinyASR couldn’t process this recording."
        case .invalidAudio:
            "TinyASR received invalid audio samples."
        }
    }
}

struct TinyASRMetadata: Decodable {
    let langs: [String]
    let tokens: [String]
    let langEmbed: [[Float]]
    let langDec: [[Float]]
    let allowedIDs: [String: [Int]]

    enum CodingKeys: String, CodingKey {
        case langs, tokens
        case langEmbed = "lang_embed"
        case langDec = "lang_dec"
        case allowedIDs = "allowed_ids"
    }

    #if arch(arm64)
    static func load(from model: TZFFile) -> Self {
        let embeddings = model.f32("lang_embed.weight")
        let languages = model.pack.languages
        var allowed: [String: [Int]] = [:]
        // The shared controls and English pieces are available in every language.
        for i in languages.indices {
            var ids = Array(0..<1_056)
            if i > 0 {
                let start = 32 + i * 1_024
                ids += start..<(start + 1_024)
            }
            let excluded = Set(model.ownedLetters.joined()).subtracting(model.ownedLetters[i])
            if !excluded.isEmpty { ids.removeAll { !excluded.isDisjoint(with: model.pieces[$0]) } }
            allowed[String(i)] = ids
        }
        return Self(
            langs: languages,
            tokens: model.pieces,
            langEmbed: languages.indices.map { Array(embeddings[($0 * 192)..<(($0 + 1) * 192)]) },
            langDec: Array(repeating: Array(repeating: 0, count: 512), count: languages.count),
            allowedIDs: allowed
        )
    }
    #endif

    static func load(from folder: URL) throws -> Self {
        let url = folder.appending(path: TinyASRPack.prefix + "metadata.json")
        let model = try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
        let count = model.langs.count
        guard model.langs == TinyASRPack.coreML.languages, model.tokens.count == 3104, model.tokens.first == "<blk>",
            model.langEmbed.count == count, model.langEmbed.allSatisfy({ $0.count == 192 }),
            model.langDec.count == count, model.langDec.allSatisfy({ $0.count == 512 })
        else { throw TinyASRError.invalidModel("metadata") }
        for index in model.langs.indices {
            guard let ids = model.allowedIDs[String(index)], ids.first == 0, ids.count > 1,
                ids.allSatisfy(model.tokens.indices.contains)
            else { throw TinyASRError.invalidModel("vocabulary") }
        }
        return model
    }

    func text(for ids: [Int]) -> String {
        var text = ""
        for id in ids where id > 2 && id != 12 {
            let piece = tokens[id]
            if !piece.hasPrefix("<") { text += piece }
        }
        return text.replacingOccurrences(of: "▁", with: " ").split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}

struct TinyASREmbeddings {
    private let values: Data
    private let scales: [Float]

    private let offset: Int

    #if arch(arm64)
    init(model: TZFFile) throws {
        let embedding = model.entry("decoder.embedding.weight")
        guard case let .quantized(bits, group, row, codes, scale, half) = embedding.payload,
            bits == 8, group == 512, row == 512, !half
        else {
            throw TinyASRError.invalidModel("token embeddings")
        }
        let count = model.pieces.count
        offset = 0
        values = model.data.subdata(in: codes..<(codes + count * 512))
        scales = model.data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            let first = scale / 4
            return bytes.bindMemory(to: Float.self)[first..<(first + count)].flatMap { repeatElement($0, count: 16) }
        }
    }
    #endif

    init(folder: URL) throws {
        let url = folder.appending(path: TinyASRPack.prefix + "embed.npz")
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        // The pinned, uncompressed NumPy archive stores q.npy and scale.npy at fixed offsets.
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        guard hash == "ebe584d6658d79ac5686cd4bd302e42684766315771411609f7bff657bc033bf" else {
            throw TinyASRError.invalidModel("token embeddings")
        }
        offset = 183
        values = data
        scales = try data.float16Values(offset: 1_589_618, count: 3_104 * 16)
    }

    func write(_ token: Int, to row: UnsafeMutablePointer<Float>) {
        values.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            let quantized = bytes.bindMemory(to: Int8.self)
            let start = offset + token * 512
            for block in 0..<16 {
                let scale = scales[token * 16 + block]
                for column in (block * 32)..<(block * 32 + 32) {
                    row[column] = Float(quantized[start + column]) * scale
                }
            }
        }
    }
}
