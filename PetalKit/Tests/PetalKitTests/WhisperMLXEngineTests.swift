import Foundation
import Testing
@testable import MLXClient

@Test
func whisperTokenizerFastDecodesByteLevelBPEAndLanguageTokens() throws {
    let dir = URL.temporaryDirectory.appending(component: UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: dir) }

    // GPT-2 byte-level BPE: 'Ġ' (U+0120) maps to ASCII space (0x20),
    // and raw UTF-8 bytes 0xC3 0xA9 ('é') map to U+00C3 ('Ã') + U+00A9 ('©').
    let json: [String: Any] = [
        "model": [
            "vocab": [
                "Hello": 10,
                "\u{0120}world": 11,
                "\u{0120}caf\u{00C3}\u{00A9}": 12,
                "!": 13,
            ]
        ],
        "added_tokens": [
            ["id": 50257, "content": "<|endoftext|>"],
            ["id": 50259, "content": "<|en|>"],
            ["id": 50262, "content": "<|es|>"],
            ["id": 50266, "content": "<|ja|>"],
        ],
    ]
    let data = try JSONSerialization.data(withJSONObject: json)
    try data.write(to: dir.appending(component: "tokenizer.json"))

    let tokenizer = try WhisperTokenizerFast(tokenizerDirectory: dir)
    #expect(tokenizer.decode(tokens: [10, 11, 12, 13, WhisperTokenizerFast.eotToken]) == "Hello world café!")
    #expect(tokenizer.languageToken(for: "en") == 50259)
    #expect(tokenizer.languageToken(for: "es") == 50262)
    #expect(tokenizer.languageToken(for: "ja") == 50266)
    #expect(tokenizer.languageToken(for: "unknown") == nil)
}

@Test
func whisperMLXEngineSplitsLongAudioAtQuietestPause() {
    let sr = 16_000
    // Short recording (<= 30s) stays a single chunk.
    let shortAudio = [Float](repeating: 0.2, count: 12 * sr)
    let shortChunks = WhisperMLXEngine.splitIntoChunks(samples: shortAudio)
    #expect(shortChunks.count == 1)
    #expect(shortChunks[0].count == shortAudio.count)

    // 40s recording with loud speech everywhere except a 0.5s silence pause around 25.0s..25.5s.
    var longAudio = [Float](repeating: 0.25, count: 40 * sr)
    for i in (25 * sr)..<(25 * sr + sr / 2) {
        longAudio[i] = 0
    }
    let chunks = WhisperMLXEngine.splitIntoChunks(samples: longAudio)
    #expect(chunks.count == 2)
    #expect(chunks[0].count <= 30 * sr)
    #expect(chunks[1].count <= 30 * sr)
    #expect(chunks[0].count + chunks[1].count == longAudio.count)
    // Split should land inside the 25.0s..25.5s silence pause.
    #expect(chunks[0].count >= 25 * sr && chunks[0].count <= 25 * sr + sr / 2)
}

@Test
func whisperMLXEngineDetectsPeriodicRepetitionLoops() {
    let normal = Array(100..<160)
    #expect(!WhisperMLXEngine.hasRepetitionLoop(normal))

    let shortLoop = Array(repeating: 42, count: 16)
    #expect(!WhisperMLXEngine.hasRepetitionLoop(shortLoop))

    let period1 = Array(100..<120) + Array(repeating: 7, count: 4)
    #expect(WhisperMLXEngine.hasRepetitionLoop(period1))

    let period3 = Array(100..<120) + [1, 2, 3, 1, 2, 3, 1, 2, 3, 1, 2, 3]
    #expect(WhisperMLXEngine.hasRepetitionLoop(period3))

    let period6 = Array(100..<110) + Array(repeating: [10, 20, 30, 40, 50, 60], count: 4).flatMap { $0 }
    #expect(WhisperMLXEngine.hasRepetitionLoop(period6))
}
