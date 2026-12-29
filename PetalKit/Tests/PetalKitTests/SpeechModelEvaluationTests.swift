import AVFoundation
import Dependencies
import DependenciesTestSupport
import DownloadClient
import Foundation
import LogClient
import MLXClient
import Shared
import Sharing
import Testing
import TranscriptionClient

/// PETAL_ASR_EVAL_MODELS limits the evaluation to comma-separated model IDs.
/// PETAL_ASR_EVAL_REPEATS repeats each warmed clip. Transcript logging requires PETAL_ASR_EVAL_PRINT_TRANSCRIPTS=1.
/// PETAL_ASR_EVAL_MANIFEST points to a JSON array of `{"set", "wav", "text"}` recordings to use instead of `say` clips.
@Suite(
    .enabled(if: ProcessInfo.processInfo.environment["PETAL_TEST_ASR_EVAL"] == "1"),
    .dependencies { $0.defaultAppStorage = .inMemory },
    .serialized
)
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
        Clip(voice: "Paulina", language: "es", text: "Mañana tenemos una reunión importante con el equipo de ventas."),
        Clip(voice: "Alice", language: "it", text: "Oggi è una bella giornata per andare al parco con gli amici."),
        Clip(voice: "Luciana", language: "pt", text: "A reunião de amanhã vai começar às nove horas da manhã."),
        Clip(voice: "Milena", language: "ru", text: "Сегодня хорошая погода. Давайте пойдём гулять после работы."),
        Clip(voice: "Lesya", language: "uk", text: "Сьогодні гарна погода. Ходімо на прогулянку після роботи."),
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
        let scratch = URL.temporaryDirectory.appending(component: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let audio = try ProcessInfo.processInfo.environment["PETAL_ASR_EVAL_MANIFEST"].map(recordings) ?? synthesizedClips(in: scratch)

        let requested = ProcessInfo.processInfo.environment["PETAL_ASR_EVAL_MODELS"]?
            .split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }
        let models = ModelOption.allCases.filter { requested?.contains($0.rawValue) ?? true }

        try #require(!models.isEmpty, "No speech models matched the requested IDs.")
        if let requested {
            try #require(Set(models.map(\.rawValue)) == Set(requested), "A requested model ID is unavailable on this Mac.")
        }
        var report = ["model | clips | en WER | worst voice or set | multilingual WER | RTFx | median | p95 | failures"]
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
        let directory = URL.temporaryDirectory.appending(component: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let clip = Clip(voice: "Samantha", language: "en", text: "Yeah, send the report to the team before Friday.")
        let url = directory.appending(path: "language.wav")
        try synthesizeSpeech(voice: clip.voice, text: clip.text, to: url)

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

    private func synthesizedClips(in directory: URL) throws -> [(clip: Clip, url: URL, duration: Double)] {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return try Self.clips.enumerated().map { index, clip in
            let url = directory.appending(path: "clip-\(index).wav")
            try synthesizeSpeech(voice: clip.voice, text: clip.text, to: url)
            return (clip, url, try audioDuration(url))
        }
    }

    private func recordings(manifest path: String) throws -> [(clip: Clip, url: URL, duration: Double)] {
        struct Entry: Decodable {
            let set: String
            let wav: String
            let text: String
            let language: String?
        }
        let entries = try JSONDecoder().decode([Entry].self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        try #require(!entries.isEmpty, "The evaluation manifest has no recordings.")
        return try entries.map { entry in
            let url = URL(fileURLWithPath: entry.wav)
            return (Clip(voice: entry.set, language: entry.language ?? "en", text: entry.text), url, try audioDuration(url))
        }
    }

    private func audioDuration(_ url: URL) throws -> Double {
        let file = try AVAudioFile(forReading: url)
        try #require(file.length > 0 && file.processingFormat.sampleRate > 0, "Invalid audio duration.")
        return Double(file.length) / file.processingFormat.sampleRate
    }

    private func evaluate(_ model: ModelOption, audio: [(clip: Clip, url: URL, duration: Double)]) async throws -> String {
        let download = DownloadClient.liveValue
        if !download.isModelDownloaded(model) {
            try await download.downloadModel(model) { _ in }
        }
        let transcription = TranscriptionClient.liveValue
        try await transcription.prepareModelIfNeeded(model)

        let env = ProcessInfo.processInfo.environment
        let repeats = max(1, Int(env["PETAL_ASR_EVAL_REPEATS"] ?? "") ?? 1)
        let logText = env["PETAL_ASR_EVAL_PRINT_TRANSCRIPTS"] == "1"
        @Shared(.spokenLanguageCode) var language
        let languages = Set(model.spokenLanguages.map(\.code))
        let clips = languages.isEmpty ? audio : audio.filter { languages.contains($0.clip.language) }
        let warmup = try #require(clips.first)
        $language.withLock { $0 = warmup.clip.language }
        _ = try await transcription.transcribe(warmup.url, model)
        var timings: [Double] = []
        var englishErrors = 0, englishWords = 0, multiErrors = 0, multiWords = 0, failures = 0
        var voiceErrors: [String: (Int, Int)] = [:]
        var audioSeconds = 0.0
        var elapsed = Duration.zero
        for (index, item) in clips.enumerated() {
            $language.withLock { $0 = item.clip.language }
            var text = ""
            var samples: [Double] = []
            do {
                for pass in 0..<repeats {
                    let start = ContinuousClock.now
                    let transcript = try await transcription.transcribe(item.url, model)
                    let duration = ContinuousClock.now - start
                    elapsed += duration
                    samples.append(Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18)
                    audioSeconds += item.duration
                    if pass == 0 {
                        text = transcript
                    } else if model.provider == .telegram, text != transcript {
                        Issue.record("TinyASR output changed on repeat \(pass + 1) of clip \(index).")
                    }
                }
                samples.sort()
                timings.append((samples[(repeats - 1) / 2] + samples[repeats / 2]) / 2)
            } catch {
                failures += 1
                Issue.record(error, "Could not transcribe clip \(index) with \(model.rawValue).")
                continue
            }
            let (errors, words) = WordErrorRate.errors(reference: item.clip.text, hypothesis: text)
            if item.clip.language == "en" {
                englishErrors += errors
                englishWords += words
                voiceErrors[item.clip.voice, default: (0, 0)].0 += errors
                voiceErrors[item.clip.voice, default: (0, 0)].1 += words
            } else {
                multiErrors += errors
                multiWords += words
                if logText { print("ASR_EVAL_ML \(model.rawValue) [\(item.clip.language)] \(text)") }
            }
            if logText && errors > 2 {
                print("ASR_EVAL_MISS \(model.rawValue) [\(item.clip.voice) \(item.url.lastPathComponent)] \(text)")
            }
        }
        await transcription.unloadModel()
        for (set, counts) in voiceErrors.sorted(by: { $0.key < $1.key }) {
            print("ASR_EVAL_SET \(model.rawValue) [\(set)] \(percent(counts.0, counts.1))")
        }

        if englishWords > 0 { #expect(englishErrors < englishWords, "English speech must beat an empty transcript.") }
        if multiWords > 0, model.provider == .telegram {
            #expect(multiErrors < multiWords, "Multilingual speech must beat an empty transcript.")
        }
        let worst = voiceErrors.filter { $0.value.1 > 0 }.max { Double($0.value.0) / Double($0.value.1) < Double($1.value.0) / Double($1.value.1) }
        timings.sort()
        func percentile(_ fraction: Double) -> String {
            guard !timings.isEmpty else { return "-" }
            let index = Double(timings.count - 1) * fraction
            let lower = timings[Int(index)]
            let upper = timings[Int(ceil(index))]
            return String(format: "%.1f ms", (lower + (upper - lower) * (index - floor(index))) * 1_000)
        }
        let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        return [
            model.rawValue,
            String(timings.count),
            percent(englishErrors, englishWords),
            worst.map { "\($0.key) \(percent($0.value.0, $0.value.1))" } ?? "-",
            percent(multiErrors, multiWords),
            String(format: "%.0fx", audioSeconds / max(seconds, 0.001)),
            percentile(0.5),
            percentile(0.95),
            "\(failures)",
        ].joined(separator: " | ")
    }

    private func percent(_ errors: Int, _ words: Int) -> String {
        words == 0 ? "-" : String(format: "%.1f%%", 100 * Double(errors) / Double(words))
    }
}

func synthesizeSpeech(voice: String, text: String, to url: URL) throws {
    for _ in 0..<2 {
        try Task.checkCancellation()
        let process = Process()
        let finished = DispatchSemaphore(value: 0)
        process.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        process.arguments = ["-v", voice, "-o", url.path, "--file-format=WAVE", "--data-format=LEI16@16000", text]
        process.terminationHandler = { _ in finished.signal() }
        try process.run()
        if finished.wait(timeout: .now() + 15) == .success {
            try #require(process.terminationStatus == 0, "say failed for \(voice)")
            return
        }
        if process.isRunning { process.terminate() }
        try #require(finished.wait(timeout: .now() + 3) == .success, "Could not stop say for \(voice)")
        try? FileManager.default.removeItem(at: url)
    }
    throw CocoaError(.executableLoad, userInfo: [NSLocalizedDescriptionKey: "Speech synthesis timed out for \(voice)."])
}
