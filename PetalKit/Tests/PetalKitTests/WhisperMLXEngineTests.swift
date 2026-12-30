import CustomDump
import DownloadClient
import Foundation
import MLX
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
func whisperGreedyDecodeStaysWithinTheWindowBudget() {
    var config = WhisperMLXEngine.DecodeConfig()
    for (limit, expected) in [(Int.min, 0), (3, 0), (4, 0), (5, 1), (224, 220), (Int.max, 440)] {
        config.maxTokensPerWindow = limit
        #expect(config.remainingTokens(after: 4) == expected)
    }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["PETAL_TEST_WHISPER_MLX_DIR"]?.isEmpty == false))
func whisperGreedyDecodeResetsAfterEndOfTextAndHonorsTokenLimit() throws {
    let path = try #require(ProcessInfo.processInfo.environment["PETAL_TEST_WHISPER_MLX_DIR"])
    let model = URL(fileURLWithPath: path, isDirectory: true)
    let tokenizer = try #require(SpeechModelFiles.whisperTokenizerDirectory(in: model))
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let samples = try WhisperMLXEngine.loadAudioSamples16kMono(from: root.appending(path: "assets/e2e/conversational_a.wav"))

    var config = WhisperMLXEngine.DecodeConfig()
    config.fallbackTemperatures = []
    let text = try autoreleasepool {
        let engine = try WhisperMLXEngine(modelDirectory: model, tokenizerDirectory: tokenizer, decodeConfig: config)
        let first = try engine.transcribe(samples: samples, languageCode: "en")
        #expect(first.lowercased().contains("coffee"))
        #expect(first.lowercased().contains("invigorated"))
        let detected = try engine.transcribe(samples: samples, languageCode: nil)
        #expect(detected.lowercased().contains("ethiopia"))

        // The last segment moves twice as the two shorter ones finish.
        func segment(_ seconds: Int) -> [Float] {
            let piece = samples.prefix(seconds * 16_000)
            return Array(piece) + Array(repeating: Float(0), count: 23 * 16_000 - piece.count)
        }
        let recording = segment(4) + segment(8) + samples
        #expect(WhisperMLXEngine.splitIntoChunks(samples: recording).count == 3)
        let combined = try engine.transcribe(samples: recording, languageCode: "en").lowercased()
        let clips = combined.components(separatedBy: "coffee").dropFirst()
        #expect(clips.count == 3)
        #expect(clips.allSatisfy { $0.contains("ethiopia") })
        #expect(clips.last?.contains("invigorated") == true)
        #expect(!clips.dropLast().contains { $0.contains("invigorated") })

        expectNoDifference(try engine.transcribe(samples: samples, languageCode: "en"), first)
        return first
    }

    // Four prompt tokens leave zero, one or three generated tokens.
    func capped(_ count: Int) throws -> String {
        try autoreleasepool {
            var limited = config
            limited.maxTokensPerWindow = 4 + count
            let engine = try WhisperMLXEngine(modelDirectory: model, tokenizerDirectory: tokenizer, decodeConfig: limited)
            return try engine.transcribe(samples: samples, languageCode: "en")
        }
    }
    expectNoDifference(try capped(0), "")
    let first = try capped(1)
    let firstThree = try capped(3)
    #expect(!first.isEmpty && firstThree.count > first.count && firstThree.hasPrefix(first))
    #expect(firstThree.count < text.count && text.hasPrefix(firstThree))

    // Force one temperature retry. Only its three sampled tokens should advance the RNG.
    config.logProbThreshold = 1
    config.noSpeechThreshold = 1
    config.fallbackTemperatures = [0.2]
    let state = MLXRandom.RandomState(seed: 0)
    let retried = try withRandomState(state) { try capped(3) }
    #expect(!retried.isEmpty)
    let expected = MLXRandom.RandomState(seed: 0)
    for _ in 0..<3 { _ = expected.next() }
    expectNoDifference(state.next().asArray(UInt32.self), expected.next().asArray(UInt32.self))
}

@Test
func whisperMLXEngineSplitsLongAudioAtQuietestPause() {
    let sr = 16_000
    let shortAudio = [Float](repeating: 0.2, count: 12 * sr)
    let shortChunks = WhisperMLXEngine.splitIntoChunks(samples: shortAudio)
    #expect(shortChunks.count == 1)
    #expect(shortChunks[0].count == shortAudio.count)

    var longAudio = [Float](repeating: 0.25, count: 40 * sr)
    for i in (25 * sr)..<(25 * sr + sr / 2) {
        longAudio[i] = 0
    }
    let chunks = WhisperMLXEngine.splitIntoChunks(samples: longAudio)
    #expect(chunks.count == 2)
    #expect(chunks[0].count <= 30 * sr)
    #expect(chunks[1].count <= 30 * sr)
    #expect(chunks[0].count + chunks[1].count == longAudio.count)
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
