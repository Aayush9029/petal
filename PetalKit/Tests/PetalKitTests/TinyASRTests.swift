import AVFoundation
@testable import DownloadClient
import Foundation
import PetalCLI
import Shared
import Testing
@testable import TinyASR

@Suite(.serialized)
struct TinyASRTests {
    @Test func modelSelectionAndLanguages() throws {
        let model = ModelOption.telegramTinyASR
        #expect(model.descriptor.provider == .telegram)
        #expect(model.descriptor.repoID == TinyASRPack.recommended.repository)
        #expect(model.languageCount == 3)
        #expect(model.requiresDownload)
        #expect(!model.supportsStreamingTranscription)
        #expect(model.spokenLanguages == [.english, .russian, .ukrainian])
        #expect(SpokenLanguage.tinyASRLanguage(chosen: .ukrainian, preferredLanguages: ["en-CA"]) == .ukrainian)
        #expect(SpokenLanguage.tinyASRLanguage(chosen: .french, preferredLanguages: ["fr-CA", "ru-RU"]) == .russian)
        #expect(SpokenLanguage.tinyASRLanguage(chosen: nil, preferredLanguages: ["de-DE"]) == .english)
        #expect(SpokenLanguage.tinyASRLanguage(chosen: nil, preferredLanguages: ["uk-UA"]) == .ukrainian)
        let latin = ModelOption.telegramTinyASRLatin
        let preferred = ["de-AT", "pt-BR", "uk-UA"]
        #expect(model.preferredSpokenLanguage(preferred) == .ukrainian)
        #expect(latin.preferredSpokenLanguage(preferred) == .portuguese)
        #expect(latin.preferredSpokenLanguage(["de-AT"]) == .english)
        #expect(latin.spokenLanguages == [.english, .spanish, .italian, .portuguese])
        #expect(latin.isSupportedOnCurrentDevice == TinyASRPack.supportsMetal)
        #expect(SpokenLanguage.tinyASRLanguage(chosen: .italian, pack: .enEsItPt) == .italian)
        #expect(SpokenLanguage.tinyASRLanguage(chosen: .russian, pack: .enEsItPt, preferredLanguages: ["pt-BR"]) == .portuguese)
        #expect(SpeechModelFiles(model)?.directory != SpeechModelFiles(latin)?.directory)
        if latin.isSupportedOnCurrentDevice {
            #expect(ModelOption.from(modelID: latin.rawValue) == latin)
            #expect(ModelOption.suggested.contains(latin))
        }
        if model.isSupportedOnCurrentDevice {
            #expect(ModelOption.suggested.contains(model))
            for id in [model.rawValue, "TinyASR", "TelegramMessenger/TinyASR", "bitsbyteslab/TinyASR-CoreML"] {
                #expect(ModelOption.from(modelID: id) == model)
            }
            let resolved = try ModelResolution.resolve(
                requestedID: "telegram-tinyasr", selectedModelID: "", fileTranscriptionModelID: "", isDownloaded: { $0 == model }
            )
            #expect(resolved == model)
        } else {
            #expect(!ModelOption.allCases.contains(model))
        }
    }

    @Test func downloadRequiresAllFilesAndCompletedReceipt() throws {
        let directory = URL.temporaryDirectory.appending(component: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = try #require(SpeechModelFiles(.telegramTinyASR))
        let receipt = SpeechModelFiles.tinyASRReceipt(.recommended)
        #expect(TinyASRPack.enRuUk.files == ["en-ru-uk.tzf.gz"])
        #expect(TinyASRPack.enEsItPt.files == ["en-es-it-pt.tzf.gz"])
        #expect(TinyASRPack.coreML.files.count == 22)
        #expect(receipt.requiredFiles == TinyASRPack.recommended.files)
        for item in receipt.requiredFiles {
            let url = directory.appending(path: item)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data([1]).write(to: url)
        }
        #expect(!model.isComplete(at: directory))
        try receipt.record(at: directory)
        #expect(model.isComplete(at: directory))
        #expect(SpeechModelFiles(.telegramTinyASRLatin)?.isComplete(at: directory) == false)
        let item = directory.appending(path: try #require(receipt.requiredFiles.first))
        let transfer = item.appendingPathExtension("aria2")
        try Data([1]).write(to: transfer)
        #expect(!model.isComplete(at: directory))
        try FileManager.default.removeItem(at: transfer)
        try Data([1, 2]).write(to: item)
        #expect(!model.isComplete(at: directory))
        try FileManager.default.removeItem(at: item)
        #expect(throws: DownloadClientFailure.self) { try receipt.record(at: directory) }
    }

    @Test func rejectsDamagedModelBeforeReadingTensorOffsets() throws {
        let directory = URL.temporaryDirectory.appending(component: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let corrupt = Data([0x1f, 0x8b, 0x08, 0, 0])
        #if arch(arm64)
        try corrupt.write(to: directory.appending(path: TinyASRPack.enRuUk.archive))
        #expect(throws: TinyASRError.self) { try TZFFile(folder: directory) }
        #endif
        try corrupt.write(to: directory.appending(path: TinyASRPack.prefix + "embed.npz"))
        #expect(throws: TinyASRError.self) { try TinyASREmbeddings(folder: directory) }
        #expect(throws: TinyASRError.self) { try corrupt.float16Values(offset: 4, count: 1) }
        let incomplete = Data(#"{"langs":["en"],"tokens":["<blk>"],"lang_embed":[[]],"lang_dec":[[]],"allowed_ids":{}}"#.utf8)
        try incomplete.write(to: directory.appending(path: TinyASRPack.prefix + "metadata.json"))
        #expect(throws: TinyASRError.invalidModel("metadata")) { try TinyASRMetadata.load(from: directory) }
    }

    @Test func cancelledLoadDoesNotReadOrCompileAModel() async {
        let task = Task<Void, Error> {
            withUnsafeCurrentTask { $0?.cancel() }
            _ = try await TinyASREngine(folder: .temporaryDirectory)
        }
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    @Test func detokenizesWordsPunctuationAndControlTokens() {
        var pieces = (0...15).map { "<reserved\($0)>" }
        pieces[3] = "▁Hello"
        pieces[4] = ","
        pieces[5] = "▁Pet"
        pieces[6] = "al"
        pieces[7] = "!"
        pieces[12] = "\""
        let model = TinyASRMetadata(langs: [], tokens: pieces, langEmbed: [], langDec: [], allowedIDs: [:])
        #expect(model.text(for: [0, 1, 2, 3, 4, 5, 6, 7, 12, 15]) == "Hello, Petal!")
        #expect(model.text(for: [0, 1, 12, 15]).isEmpty)
    }

    @Test func decoderProjectionsKeepRowOrderAndAddBias() throws {
        let rows = 1_056
        var weights = [Float](repeating: 0, count: rows * 512)
        let bias = (0..<rows).map { Float($0 % 7) * 0.125 }
        let input = (0..<512).map { Float($0 % 37) / 32 }
        for row in 0..<rows { weights[row * 512 + row % 512] = 0.5 }
        for half in [false, true] {
            let projection = DecoderProjection(weights, bias: bias, useHalfPrecision: half)
            var source = input
            var output = [Float](repeating: -1, count: rows)
            try projection.apply(&source, into: &output)
            #expect(source == input)
            #expect(output.indices.allSatisfy { output[$0] == input[$0 % 512] * 0.5 + bias[$0] })
        }
    }

    @Test func joinsOverlappingEncoderWindowsWithoutDroppingOrDuplicatingFrames() throws {
        for limit in [1_319, 1_800] {
            let capacity = (limit - 5) / 4
            for count in [limit - 1, limit, limit + 1, limit + 2, 2 * limit - 185, 2 * limit + 7, 9_024] {
                let total = (count - 5) / 4
                var features = [Float](repeating: 1, count: count * 80)
                for i in stride(from: 0, to: features.count, by: 24_000) {
                    features[i] = -10
                }
                let windows = try EncoderWindow.plan(features: features, limit: limit)
                var rows: [Float] = []
                for window in windows {
                    #expect(window.input.count <= limit)
                    #expect(window.input.lowerBound.isMultiple(of: 16))
                    #expect(window.input.upperBound <= count)
                    let frameCount = (window.input.count - 5) / 4
                    #expect(frameCount <= capacity)
                    let offset = window.input.lowerBound / 4
                    let values = (offset..<(offset + frameCount)).flatMap { repeatElement(Float($0), count: 512) }
                    try window.append(values, to: &rows)
                }
                #expect(rows.count == total * 512)
                #expect((0..<total).allSatisfy { rows[$0 * 512] == Float($0) && rows[$0 * 512 + 511] == Float($0) })
            }
        }
    }

    @Test func encoderPlansCoverEveryPossibleClipLength() throws {
        for limit in [1_319, 1_800] {
            for count in limit...9_024 {
                for selectFirst in [true, false] {
                    let windows = try EncoderWindow.plan(count: count, limit: limit) { _, range in
                        selectFirst ? range.lowerBound : range.upperBound
                    }
                    guard windows.first?.output.lowerBound == 0, windows.last?.output.upperBound == (count - 5) / 4,
                        zip(windows, windows.dropFirst()).allSatisfy({ $0.output.upperBound - $1.output.lowerBound == 4 })
                    else {
                        Issue.record("Invalid overlap at \\(count) frames (capacity \\(limit))")
                        return
                    }
                }
            }
        }
    }

    @Test func decodesEachRowExactlyOnceAsTheNextWindowRuns() throws {
        struct IndexedEncoder: TinyASREncoding {
            let maxFrames = 1_319

            func encode(_ features: ArraySlice<Float>, language: Int, whileEncoding: () throws -> Void) throws -> [Float] {
                let count = features.count / 80
                try #require(count <= maxFrames)
                try whileEncoding()
                let start = features.startIndex / 80 / 4
                return (start..<(start + (count - 5) / 4)).flatMap { repeatElement(Float($0), count: 512) }
            }
        }

        let encoder = IndexedEncoder()
        for count in [1_319, 1_320, 1_321, 3_175, 9_024] {
            var rows: [Int] = []
            let features = [Float](repeating: 0, count: count * 80)
            try encoder.encodeSpeech(features, language: 0) { frames, total in
                #expect(total == (count - 5) / 4)
                for index in stride(from: frames.startIndex, to: frames.endIndex, by: 512) {
                    rows.append(Int(frames[index]))
                }
            }
            #expect(rows == Array(0..<((count - 5) / 4)))
        }
    }

    @Test func longInputCutsInAPauseAndKeepsTheLastSyllable() {
        let limit = 18 * 16_000
        let pause = 16 * 16_000
        var samples = [Float](repeating: 0.25, count: limit + 1)
        samples.replaceSubrange((pause - 800)..<(pause + 800), with: repeatElement(0, count: 1_600))
        let boundary = TinyASREngine.nextBoundary(in: samples, from: 0, limit: limit)
        #expect(abs(boundary - pause) <= 200)
        #expect(TinyASREngine.nextBoundary(in: samples, from: pause, limit: limit) == samples.count)
        #expect(TinyASREngine.nextBoundary(in: samples, from: 1, limit: limit) == samples.count)
    }

    @Test func fileInputPreservesEverySampleAcrossReadSizesAndShortTails() throws {
        let limit = 90 * 16_000
        let pause = limit - 32_000
        var samples = [Float](repeating: 0.25, count: limit * 2 + 1)
        samples.replaceSubrange((pause - 800)..<(pause + 800), with: repeatElement(0, count: 1_600))
        samples[0] = 0.5
        samples[samples.count - 1] = 1
        for count in [limit, limit + 1, samples.count] {
            let whole = Array(samples.prefix(count))
            var expected = [Int]()
            while (expected.last ?? 0) < count {
                expected.append(TinyASREngine.nextBoundary(in: whole, from: expected.last ?? 0, limit: limit))
            }
            for size in [4_093, limit + 4_800, samples.count] {
                var consumed = 0
                var cuts = [Int]()
                let text = try TinyASREngine.transcribeFile { receive in
                    try samples.withUnsafeBufferPointer { buffer in
                        for start in stride(from: 0, to: count, by: size) {
                            try receive(UnsafeBufferPointer(rebasing: buffer[start..<min(start + size, count)]))
                        }
                    }
                } decode: { chunk in
                    let end = min(count, consumed + chunk.count)
                    #expect(chunk.count <= limit)
                    #expect(chunk.elementsEqual(samples[consumed..<end]))
                    consumed = end
                    cuts.append(end)
                    return end == count ? "end" : (cuts.count == 1 ? "start" : "")
                }
                #expect(consumed == count)
                #expect(cuts == expected)
                #expect(text == (count == limit ? "end" : "start end"))
            }
        }
    }

    @Test func fileInputHandlesEmptyReadsAndStopsOnFailure() throws {
        let empty = try TinyASREngine.transcribeFile { receive in
            try receive(UnsafeBufferPointer(start: nil, count: 0))
        } decode: { _ in
            Issue.record("Empty input should not reach the decoder.")
            return ""
        }
        #expect(empty.isEmpty)
        let samples = [Float](repeating: 0.2, count: 91 * 16_000)
        #expect(throws: CancellationError.self) {
            try TinyASREngine.transcribeFile { receive in
                try samples.withUnsafeBufferPointer(receive)
                Issue.record("Reading continued after a failed decode.")
            } decode: { _ in
                throw CancellationError()
            }
        }
    }

    @Test(
        .enabled(if: ProcessInfo.processInfo.environment["PETAL_TEST_TINYASR"] == "1"),
        arguments: ModelOption.allCases.filter { $0.provider == .telegram }
    )
    func downloadedModelRecognizesSpeechAndResetsBetweenLanguages(_ model: ModelOption) async throws {
        let client = DownloadClient.liveValue
        if !client.isModelDownloaded(model) {
            try await client.downloadModel(model) { _ in }
        }
        let folder = try #require(client.modelDirectoryURL(model))
        let engine = try await TinyASREngine(folder: folder, pack: model == .telegramTinyASR ? .recommended : .enEsItPt)
        try checkTranscription(engine)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["PETAL_TEST_TINYASR_COREML_DIR"] != nil))
    func coreMLFallbackRecognizesSpeechAndReusesBuffers() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["PETAL_TEST_TINYASR_COREML_DIR"])
        let engine = try await TinyASREngine(folder: URL(fileURLWithPath: path), pack: .coreML)
        try checkTranscription(engine)
    }

    private func checkTranscription(_ engine: TinyASREngine) throws {
        #expect(try engine.transcribe([]).isEmpty)
        #expect(try engine.transcribe(Array(repeating: 0, count: 16_000)).isEmpty)
        let hum = (0..<48_000).map { 0.03 * sinf(2 * .pi * 60 * Float($0) / 16_000) }
        #expect(try engine.transcribe(hum).isEmpty)
        #expect(throws: TinyASRError.self) { try engine.transcribe([.nan]) }
        #expect(throws: TinyASRError.self) { try engine.transcribe([], language: "fr") }

        let cases =
            [
                SpeechModelEvaluationTests.Clip(voice: "Samantha", language: "en", text: SpeechModelEvaluationTests.englishSentences[0])
            ] + SpeechModelEvaluationTests.multilingualClips
        var first: [Float] = []
        var reference = ""
        for clip in cases where engine.pack.languages.contains(clip.language) {
            let code = clip.language
            let samples = try synthesize(voice: clip.voice, text: clip.text)
            try #require(
                samples.count >= 16_000 && samples.contains { abs($0) > 0.01 },
                "Expected one second of \(code) speech, got \(samples.count) samples")
            let transcript = try engine.transcribe(samples, language: code)
            #expect(WordErrorRate.errors(reference: clip.text, hypothesis: transcript).errors <= 1, "\(code) decoded \(transcript)")
            if code == "en" {
                first = samples
                reference = transcript
            }
        }
        #expect(try engine.transcribe(first) == reference)
        let phrase = first + Array(repeating: Float.zero, count: 8_000)
        let repeats = 90 * 16_000 / phrase.count + 2
        let longer = Array(repeating: phrase, count: repeats).flatMap { $0 }
        let transcript = try engine.transcribe(longer)
        let words = WordErrorRate.normalize(transcript)
        #expect(words.filter { $0 == "quarterly" }.count == repeats)
        #expect(words.last == "afternoon")
        #expect(try engine.transcribe(first) == reference)
    }

    private func synthesize(voice: String, text: String) throws -> [Float] {
        let url = URL.temporaryDirectory.appending(component: UUID().uuidString + ".wav")
        defer { try? FileManager.default.removeItem(at: url) }
        try synthesizeSpeech(voice: voice, text: text, to: url)
        let file = try AVAudioFile(forReading: url)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: buffer)
        let channel = try #require(buffer.floatChannelData?[0])
        return Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
    }
}
