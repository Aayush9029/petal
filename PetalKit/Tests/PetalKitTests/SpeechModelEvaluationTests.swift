import Dependencies
import DownloadClient
import Foundation
import LogClient
import MLXClient
import Shared
import Sharing
import Testing
import TranscriptionClient

/// PETAL_ASR_EVAL_MODELS limits the evaluation to comma-separated model IDs.
/// PETAL_ASR_EVAL_MANIFEST points to a JSON array of `{"set", "wav", "text"}` recordings to use instead of `say` clips.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["PETAL_TEST_ASR_EVAL"] == "1"), .serialized)
struct SpeechModelEvaluationTests {
    struct Clip: Sendable {
        let voice: String
        let language: String
        let text: String
    }

    static let englishVoices = ["Samantha", "Daniel", "Karen", "Rishi", "Tessa"]
    static let englishSentences = [
        "Please send the quarterly report to the finance team before Friday afternoon.",
        "The meeting has been moved to three thirty tomorrow in conference room B.",
        "I refactored the Python script to use async functions and it runs twice as fast now.",
        "Can you push the latest changes to the main branch and open a pull request?",
        "My flight lands at seven forty five, so I will probably be late for dinner.",
        "The new model transcribes speech on device without sending audio to the cloud.",
        "Remind me to buy milk, eggs, bread, and coffee on the way home.",
        "Our revenue grew by twelve percent compared to the same quarter last year.",
        "She said the Kubernetes cluster keeps restarting because of a memory leak.",
        "Honestly, I think we should ship the beta next week and fix the rest later.",
    ]
    static let multilingualClips = [
        Clip(voice: "Mónica", language: "es", text: "Mañana tenemos una reunión importante con el equipo de ventas."),
        Clip(voice: "Thomas", language: "fr", text: "Je voudrais réserver une table pour quatre personnes ce soir."),
        Clip(voice: "Anna", language: "de", text: "Bitte schicken Sie mir die Unterlagen bis Ende der Woche."),
    ]

    static var clips: [Clip] {
        englishVoices.flatMap { voice in
            englishSentences.map { Clip(voice: voice, language: "en", text: $0) }
        } + multilingualClips
    }

    @Test
    func evaluateSpeechModels() async throws {
        let audio = try ProcessInfo.processInfo.environment["PETAL_ASR_EVAL_MANIFEST"].map(recordings) ?? synthesizedClips()

        let requested = ProcessInfo.processInfo.environment["PETAL_ASR_EVAL_MODELS"]?
            .split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }
        let models = ModelOption.allCases.filter { requested?.contains($0.rawValue) ?? true }

        try #require(!models.isEmpty, "No speech models matched the requested IDs.")
        var report = ["model | en WER | worst voice or set | multilingual WER | RTFx | failures"]
        for model in models {
            let result = try await withDependencies {
                $0.logClient.debug = { _, _ in }
                $0.logClient.error = { _, _ in }
                $0.mlxClient = .liveValue
                $0.downloadClient = .liveValue
            } operation: {
                try await evaluate(model, audio: audio)
            }
            report.append(result)
            print("ASR_EVAL \(result)")
        }
        print("ASR_EVAL_REPORT\n" + report.joined(separator: "\n"))
    }

    @Test
    func qwenUsesTheSpokenLanguage() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "petal-asr-eval")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let clip = Clip(voice: "Samantha", language: "en", text: "Yeah, send the report to the team before Friday.")
        let url = directory.appending(path: "language.wav")
        try synthesize(clip, to: url)

        try await withDependencies {
            $0.logClient.debug = { _, _ in }
            $0.logClient.error = { _, _ in }
            $0.mlxClient = .liveValue
            $0.downloadClient = .liveValue
        } operation: {
            @Shared(.spokenLanguageCode) var code
            let transcription = TranscriptionClient.liveValue
            try await transcription.prepareModelIfNeeded(.qwen3ASR17B8bit)
            var texts: [String: String] = [:]
            for language in ["", "en", "hi"] {
                $code.withLock { $0 = language }
                texts[language] = try await transcription.transcribe(url, .qwen3ASR17B8bit)
                print("ASR_LANGUAGE [\(language)] \(texts[language] ?? "")")
            }
            $code.withLock { $0 = "" }
            await transcription.unloadModel()

            let english = WordErrorRate.errors(reference: clip.text, hypothesis: texts["en"] ?? "")
            #expect(english.0 <= 1)
            #expect(texts["hi"] != texts["en"])
        }
    }

    private func synthesizedClips() throws -> [(clip: Clip, url: URL, duration: Double)] {
        let directory = FileManager.default.temporaryDirectory.appending(path: "petal-asr-eval")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return try Self.clips.enumerated().map { index, clip in
            let url = directory.appending(path: "clip-\(index).wav")
            if !FileManager.default.fileExists(atPath: url.path) {
                try synthesize(clip, to: url)
            }
            return (clip, url, try wavDuration(url))
        }
    }

    private func recordings(manifest path: String) throws -> [(clip: Clip, url: URL, duration: Double)] {
        struct Entry: Decodable {
            let set: String
            let wav: String
            let text: String
        }
        let entries = try JSONDecoder().decode([Entry].self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        return try entries.map { entry in
            let url = URL(fileURLWithPath: entry.wav)
            return (Clip(voice: entry.set, language: "en", text: entry.text), url, try wavDuration(url))
        }
    }

    /// Expects 16 kHz mono 16-bit PCM.
    private func wavDuration(_ url: URL) throws -> Double {
        let size = try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int ?? 0
        return Double(max(size - 44, 0)) / 32_000
    }

    private func evaluate(_ model: ModelOption, audio: [(clip: Clip, url: URL, duration: Double)]) async throws -> String {
        let download = DownloadClient.liveValue
        if !download.isModelDownloaded(model) {
            try await download.downloadModel(model) { _ in }
        }
        let transcription = TranscriptionClient.liveValue
        try await transcription.prepareModelIfNeeded(model)

        var englishErrors = 0, englishWords = 0, multiErrors = 0, multiWords = 0, failures = 0
        var voiceErrors: [String: (Int, Int)] = [:]
        var audioSeconds = 0.0
        var elapsed = Duration.zero
        for item in audio {
            let start = ContinuousClock.now
            let text: String
            do {
                text = try await transcription.transcribe(item.url, model)
            } catch {
                failures += 1
                Issue.record(error, "Could not transcribe \(item.url.lastPathComponent) with \(model.rawValue).")
                continue
            }
            elapsed += ContinuousClock.now - start
            audioSeconds += item.duration
            let (errors, words) = WordErrorRate.errors(reference: item.clip.text, hypothesis: text)
            if item.clip.language == "en" {
                englishErrors += errors
                englishWords += words
                voiceErrors[item.clip.voice, default: (0, 0)].0 += errors
                voiceErrors[item.clip.voice, default: (0, 0)].1 += words
            } else {
                multiErrors += errors
                multiWords += words
                print("ASR_EVAL_ML \(model.rawValue) [\(item.clip.language)] \(text)")
            }
            if errors > 2 {
                print("ASR_EVAL_MISS \(model.rawValue) [\(item.clip.voice) \(item.url.lastPathComponent)] \(text)")
            }
        }
        await transcription.unloadModel()
        for (set, counts) in voiceErrors.sorted(by: { $0.key < $1.key }) {
            print("ASR_EVAL_SET \(model.rawValue) [\(set)] \(percent(counts.0, counts.1))")
        }

        #expect(englishErrors < englishWords, "English speech must score better than an empty transcript.")
        let worst = voiceErrors.max { Double($0.value.0) / Double($0.value.1) < Double($1.value.0) / Double($1.value.1) }
        let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        return [
            model.rawValue,
            percent(englishErrors, englishWords),
            worst.map { "\($0.key) \(percent($0.value.0, $0.value.1))" } ?? "-",
            percent(multiErrors, multiWords),
            String(format: "%.0fx", audioSeconds / max(seconds, 0.001)),
            "\(failures)",
        ].joined(separator: " | ")
    }

    private func percent(_ errors: Int, _ words: Int) -> String {
        words == 0 ? "-" : String(format: "%.1f%%", 100 * Double(errors) / Double(words))
    }

    private func synthesize(_ clip: Clip, to url: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        process.arguments = ["-v", clip.voice, "-o", url.path, "--file-format=WAVE", "--data-format=LEI16@16000", clip.text]
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0, "say failed for \(clip.voice)")
    }
}
