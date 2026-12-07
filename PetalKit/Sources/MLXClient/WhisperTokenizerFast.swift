import Foundation

/// Lightweight byte-level BPE decoder for Whisper Large V3 `tokenizer.json`.
///
/// Only parses the vocab and added tokens needed for decoding and language/special token lookup,
/// avoiding the expensive BPE merge table construction required for encoding.
struct WhisperTokenizerFast: Sendable {
    static let eotToken = 50257
    static let sotToken = 50258
    static let firstLanguageToken = 50259
    static let lastLanguageToken = 50358
    static let translateToken = 50359
    static let transcribeToken = 50360
    static let sotLmToken = 50361
    static let sotPrevToken = 50362
    static let noSpeechToken = 50363
    static let noTimestampsToken = 50364
    static let timestampBeginToken = 50365
    static let vocabSize = 51866

    /// Pre-decoded raw UTF-8 bytes for each vocab token ID (`0..<50257`).
    private let tokenBytes: [[UInt8]]
    let languageCodeToToken: [String: Int]
    let tokenToLanguageCode: [Int: String]

    init(tokenizerDirectory: URL) throws {
        let tokenizerURL = tokenizerDirectory.appending(path: "tokenizer.json")
        let data = try Data(contentsOf: tokenizerURL, options: .mappedIfSafe)
        let root = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        guard let model = root?["model"] as? [String: Any],
              let vocab = model["vocab"] as? [String: Int]
        else {
            throw WhisperTokenizerError.invalidTokenizerJSON
        }

        let unicodeToByte = Self.makeUnicodeToByteTable()
        var bytesTable = Array(repeating: [UInt8](), count: Self.eotToken)
        for (tokenString, id) in vocab where id >= 0 && id < Self.eotToken {
            var bytes = [UInt8]()
            bytes.reserveCapacity(tokenString.unicodeScalars.count)
            for scalar in tokenString.unicodeScalars {
                if let b = unicodeToByte[scalar.value] {
                    bytes.append(b)
                } else {
                    for utf8Byte in String(scalar).utf8 {
                        bytes.append(utf8Byte)
                    }
                }
            }
            bytesTable[id] = bytes
        }
        self.tokenBytes = bytesTable

        var codeToToken: [String: Int] = [:]
        var tokenToCode: [Int: String] = [:]
        if let addedTokens = root?["added_tokens"] as? [[String: Any]] {
            for entry in addedTokens {
                guard let id = entry["id"] as? Int,
                      let content = entry["content"] as? String,
                      id >= Self.firstLanguageToken,
                      id <= Self.lastLanguageToken,
                      content.hasPrefix("<|"),
                      content.hasSuffix("|>")
                else { continue }
                let code = String(content.dropFirst(2).dropLast(2))
                codeToToken[code] = id
                tokenToCode[id] = code
            }
        }
        self.languageCodeToToken = codeToToken
        self.tokenToLanguageCode = tokenToCode
    }

    func decode(tokens: [Int]) -> String {
        var bytes = [UInt8]()
        bytes.reserveCapacity(tokens.count * 4)
        for token in tokens where token >= 0 && token < tokenBytes.count {
            bytes.append(contentsOf: tokenBytes[token])
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    func languageToken(for code: String) -> Int? {
        languageCodeToToken[code]
    }

    /// Standard GPT-2 / Whisper byte-level BPE unicode scalar -> byte mapping.
    private static func makeUnicodeToByteTable() -> [UInt32: UInt8] {
        var bs: [UInt8] = []
        bs.append(contentsOf: UInt8(33)...UInt8(126))   // '!'...'~'
        bs.append(contentsOf: UInt8(161)...UInt8(172))  // '¡'...'¬'
        bs.append(contentsOf: UInt8(174)...UInt8(255))  // '®'...'ÿ'
        var cs: [UInt32] = bs.map(UInt32.init)
        var n: UInt32 = 0
        for b in 0...255 {
            let byte = UInt8(b)
            if !bs.contains(byte) {
                bs.append(byte)
                cs.append(256 + n)
                n += 1
            }
        }
        var table: [UInt32: UInt8] = [:]
        table.reserveCapacity(256)
        for (byte, scalar) in zip(bs, cs) {
            table[scalar] = byte
        }
        return table
    }
}

enum WhisperTokenizerError: Error {
    case invalidTokenizerJSON
}
