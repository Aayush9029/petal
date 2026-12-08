import Foundation
@testable import MLXClient
import Testing

@Suite
struct FastMLXTokenizerTests {
    @Test
    func fastQwen3TokenizerDecodesByteLevelBPEAndAddedTokens() throws {
        let dir = URL.temporaryDirectory.appending(path: "petal-qwen3-tok-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // "Hello", " world" ("Ġ" = U+0120 maps to space 0x20), "!" and escaped quote "\"", plus UTF-8 byte sequence for "é" (0xC3 0xA9 -> "Ã©")
        let vocabJSON = """
        {
          "Hello": 0,
          "\\u0120world": 1,
          "!": 2,
          "\\\"": 3,
          "\\u00c3\\u00a9": 4
        }
        """
        let configJSON = """
        {
          "added_tokens_decoder": {
            "151704": { "content": "<asr_text>" }
          }
        }
        """
        try Data(vocabJSON.utf8).write(to: dir.appending(path: "vocab.json"))
        try Data(configJSON.utf8).write(to: dir.appending(path: "tokenizer_config.json"))

        let tokenizer = try FastQwen3Tokenizer(modelDir: dir)
        #expect(tokenizer.decode(tokens: [0, 1, 2]) == "Hello world!")
        #expect(tokenizer.decode(tokens: [151704, 0, 1, 3]) == "<asr_text>Hello world\"")
        #expect(tokenizer.decode(tokens: [4]) == "é")
        #expect(tokenizer.tokenId(for: "Hello") == 0)
        #expect(tokenizer.tokenId(for: "missing") == nil)
    }

    @Test
    func fastQwen3TokenizerFallsBackToTokenizerJSONAddedTokens() throws {
        let dir = URL.temporaryDirectory.appending(path: "petal-qwen3-tok-v5-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let vocabJSON = """
        {
          "Hello": 0,
          "\\u0120world": 1
        }
        """
        let configJSON = """
        {
          "tokenizer_class": "TokenizersBackend"
        }
        """
        let tokenizerJSON = """
        {
          "added_tokens": [
            { "id": 151704, "content": "<asr_text>" }
          ]
        }
        """
        try Data(vocabJSON.utf8).write(to: dir.appending(path: "vocab.json"))
        try Data(configJSON.utf8).write(to: dir.appending(path: "tokenizer_config.json"))
        try Data(tokenizerJSON.utf8).write(to: dir.appending(path: "tokenizer.json"))

        let tokenizer = try FastQwen3Tokenizer(modelDir: dir)
        #expect(tokenizer.decode(tokens: [151704, 0, 1]) == "<asr_text>Hello world")
    }

    @Test
    func fastTekkenTokenizerDecodesBase64VocabAndSkipsSpecialTokens() throws {
        let dir = URL.temporaryDirectory.appending(path: "petal-tekken-tok-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let helloB64 = Data("Hello".utf8).base64EncodedString()
        let spaceWorldB64 = Data(" world".utf8).base64EncodedString()
        let cafeB64 = Data(" café".utf8).base64EncodedString()

        let tekkenJSON = """
        {
          "config": {
            "default_num_special_tokens": 100
          },
          "vocab": [
            {"rank": 0, "token_bytes": "\(helloB64)", "token_str": "Hello"},
            {"rank": 1, "token_bytes": "\(spaceWorldB64)", "token_str": " world"},
            {"rank": 2, "token_bytes": "\(cafeB64)", "token_str": " café"}
          ],
          "special_tokens": [
            {"rank": 0, "token_str": "<unk>"},
            {"rank": 1, "token_str": "<s>"},
            {"rank": 2, "token_str": "</s>"},
            {"rank": 32, "token_str": "[STREAMING_PAD]"}
          ]
        }
        """
        try Data(tekkenJSON.utf8).write(to: dir.appending(path: "tekken.json"))

        let tokenizer = try FastTekkenTokenizer(modelDir: dir)
        #expect(tokenizer.nSpecial == 100)
        #expect(tokenizer.decode(tokenIds: [1, 32, 100, 32, 101, 102, 2]) == "Hello world café")
    }
}
