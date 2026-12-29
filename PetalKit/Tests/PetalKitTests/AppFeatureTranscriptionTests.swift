import AudioClient
import CustomDump
import DependenciesTestSupport
import DownloadClient
import Foundation
import FoundationModelClient
import HistoryClient
import LogClient
import PasteClient
import Shared
import SoundClient
import Testing
import TranscriptionClient
@testable import AppFeature

@MainActor
@Suite(.dependencies {
    $0.date = .constant(Date(timeIntervalSince1970: 2_000_000))
    $0.uuid = .incrementing
    $0.continuousClock = ImmediateClock()
    $0.soundClient.play = { _ in }
    $0.transcriptionClient.audioDurationSeconds = { _ in 10 }
    $0.transcriptionClient.importAudio = { _, _ in }
    $0.transcriptionClient.transcribe = { _, _, _ in "some words" }
    $0.notificationClient.post = { _ in }
})
struct AppFeatureTranscriptionTests {
    @Test(.dependencies {
        $0.defaultAppStorage = .inMemory
        $0.downloadClient.modelDirectoryURL = { _ in nil }
    })
    func `Telegram models are visible before download but language choices wait for installation`() {
        let model = makeModel()
        let settings = SettingsViewModel(appModel: model)
        let telegram = settings.visibleModelOptions.filter { $0.provider == .telegram }
        #expect(telegram == ModelOption.allCases.filter { $0.provider == .telegram })
        for option in telegram {
            model.modelDownloadViewModel.$selectedModelID.withLock { $0 = option.rawValue }
            #expect(settings.downloadState(for: option) == .needsDownload)
            #expect(!settings.offersSpokenLanguageChoice)
            #expect(settings.spokenLanguageOptions.isEmpty)
        }
    }

    @Test(.dependencies {
        $0.defaultAppStorage = .inMemory
        $0.downloadClient.modelDirectoryURL = { $0.provider == .telegram ? URL.temporaryDirectory : nil }
    })
    func `language choices follow the active dictation and file models`() {
        guard ModelOption.allCases.contains(.telegramTinyASRLatin) else { return }
        let model = makeModel()
        model.modelDownloadViewModel.$selectedModelID.withLock { $0 = ModelOption.telegramTinyASR.rawValue }
        let settings = SettingsViewModel(appModel: model)
        #expect(settings.offersSpokenLanguageChoice)
        #expect(settings.spokenLanguage == nil)
        #expect(settings.spokenLanguageDescription.contains(ModelOption.telegramTinyASR.preferredSpokenLanguage().name))
        #expect(Set(settings.spokenLanguageOptions) == [.english, .russian, .ukrainian])
        settings.spokenLanguagePicked(.ukrainian)
        #expect(settings.spokenLanguage == .ukrainian)

        settings.fileTranscriptionModel = .telegramTinyASRLatin
        #expect(Set(settings.spokenLanguageOptions) == [.english, .russian, .ukrainian, .spanish, .italian, .portuguese])
        settings.spokenLanguagePicked(.portuguese)
        settings.fileTranscriptionModel = nil
        #expect(settings.spokenLanguage == nil)
        model.modelDownloadViewModel.$selectedModelID.withLock { $0 = ModelOption.telegramTinyASRLatin.rawValue }
        #expect(settings.spokenLanguage == .portuguese)
        settings.spokenLanguagePicked(nil)
        #expect(settings.spokenLanguage == nil)
        #expect(settings.spokenLanguageDescription.contains(ModelOption.telegramTinyASRLatin.preferredSpokenLanguage().name))
        model.modelDownloadViewModel.$selectedModelID.withLock { $0 = ModelOption.parakeetTDTCTC110M.rawValue }
        #expect(!settings.offersSpokenLanguageChoice)
        settings.fileTranscriptionModel = .telegramTinyASRLatin
        #expect(settings.offersSpokenLanguageChoice)
        #expect(Set(settings.spokenLanguageOptions) == [.english, .spanish, .italian, .portuguese])
    }

    @Test
    func `another drop cannot take over a history reprocessing request during capture preflight`() async throws {
        let gate = AsyncGate()
        let preflights = LockIsolated(0)
        let saves = LockIsolated<[(recording: HistoryRecording, replacing: TranscriptHistoryEntry?)]>([])
        let entry = historyEntry()
        let model = withDependencies {
            $0.audioClient.isRecording = {
                let first = preflights.withValue { count in
                    count += 1
                    return count == 1
                }
                if first { await gate.wait() }
                return false
            }
            $0.historyClient.historyAudioURL = { _ in URL.temporaryDirectory.appending(path: "original.wav") }
            $0.historyClient.save = { recording, _, replacing in
                saves.withValue { $0.append((recording, replacing)) }
                return true
            }
        } operation: {
            makeModel(with: entry)
        }

        let reprocessing = Task { await model.reprocessTranscriptHistoryButtonTapped(entry.id, cleansUp: false) }
        await gate.waitUntilWaiting()
        await model.audioFilesDropped([URL.temporaryDirectory.appending(path: "other.wav")])
        await gate.open()
        await reprocessing.value

        #expect(preflights.value == 1)
        #expect(saves.value.count == 1)
        let saved = try #require(saves.value.first)
        #expect(saved.recording.id == entry.id)
        #expect(saved.recording.timestamp == entry.timestamp)
        #expect(saved.replacing == entry)
    }

    @Test
    func `transcribing again with cleanup saves the cleaned text and the original`() async {
        let saves = LockIsolated<[HistoryText]>([])
        let entry = historyEntry()
        let model = withDependencies {
            $0.historyClient.historyAudioURL = { _ in URL.temporaryDirectory.appending(path: "original.wav") }
            $0.historyClient.save = { _, texts, _ in
                saves.withValue { $0 += texts }
                return true
            }
            $0.foundationModelClient.isAvailable = { true }
            $0.foundationModelClient.refine = { _, _ in "Some words." }
        } operation: {
            makeModel(with: entry)
        }
        model.$cleanupModel.withLock { $0 = .appleIntelligence }

        await model.reprocessTranscriptHistoryButtonTapped(entry.id, cleansUp: true)

        expectNoDifference(saves.value, [
            HistoryText(mode: "verbatim", text: "Some words.", pasteResult: "copied_only"),
            HistoryText(mode: "original", text: "some words", pasteResult: "skipped"),
        ])
    }

    @Test(.dependencies {
        $0.logClient.debug = { _, _ in }
        $0.transcriptionClient.transcribe = { _, _, _ in "um uh" }
    })
    func `cleaning up a recording of only filler words leaves the clipboard as it was`() async {
        let copies = LockIsolated<[String]>([])
        let entry = historyEntry()
        let model = withDependencies {
            $0.historyClient.historyAudioURL = { _ in URL.temporaryDirectory.appending(path: "original.wav") }
            $0.historyClient.save = { _, _, _ in true }
            $0.foundationModelClient.isAvailable = { true }
            $0.pasteClient.copy = { text in copies.withValue { $0.append(text) } }
        } operation: {
            makeModel(with: entry)
        }
        model.$cleanupModel.withLock { $0 = .appleIntelligence }

        await model.reprocessTranscriptHistoryButtonTapped(entry.id, cleansUp: true)

        #expect(copies.value.isEmpty)
    }

    @Test(arguments: [false, true])
    func `recovery tries an unfinished recording once, so a bad file cannot fail at every launch`(decoderFails: Bool) async throws {
        let audio = URL.temporaryDirectory.appending(path: UUID().uuidString).appendingPathExtension("wav")
        let bytes = Data([0, 0])
        try bytes.write(to: audio)
        defer { try? FileManager.default.removeItem(at: audio) }
        let copies = LockIsolated<[String]>([])
        let message = await withDependencies {
            $0.logClient.info = { _, _ in }
            $0.logClient.debug = { _, _ in }
            $0.logClient.error = { _, _ in }
            $0.audioClient.unfinishedRecordings = { [audio] }
            $0.transcriptionClient.transcribe = { _, _, _ in
                if decoderFails { throw CocoaError(.fileReadCorruptFile) }
                return ""
            }
            $0.pasteClient.copy = { text in copies.withValue { $0.append(text) } }
            $0.historyClient.save = { _, _, _ in false }
        } operation: {
            let model = makeModel()
            await model.recoverUnfinishedRecordings()
            return model.menuTransientMessage
        }

        #expect(message == (decoderFails ? "Transcription failed" : nil))
        #expect(copies.value.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: audio.path))
    }

    @Test
    func `the dictionary spells a misheard word the user's way, only as a whole word`() {
        let entries = [
            DictionaryEntry(id: .init(UUID(0)), word: "Petal", soundsLike: "pedal, petals app"),
            DictionaryEntry(id: .init(UUID(1)), word: "OpenAI", soundsLike: "open ai"),
        ]

        expectNoDifference(
            TranscriptDictionary.apply(entries, to: "Pedal and the petals app use Open  AI, not pedals or openair."),
            "Petal and the Petal use OpenAI, not pedals or openair."
        )
    }

    @Test(.dependencies { $0.transcriptionClient.transcribe = { _, _, _ in "I dictate with pedal." } })
    func `a new install hears pedal and writes Petal in the saved transcript`() async throws {
        let saves = LockIsolated<[HistoryText]>([])
        let entry = historyEntry()
        let model = withDependencies {
            $0.historyClient.historyAudioURL = { _ in URL.temporaryDirectory.appending(path: "original.wav") }
            $0.historyClient.save = { _, texts, _ in
                saves.withValue { $0 += texts }
                return true
            }
        } operation: {
            makeModel(with: entry)
        }

        await model.reprocessTranscriptHistoryButtonTapped(entry.id, cleansUp: false)

        expectNoDifference(saves.value.map(\.text), ["I dictate with Petal."])
    }

    @Test
    func `the draft row adds a complete word at the top and starts a new draft`() {
        let model = DictionaryModel()
        model.draftHeard = "open ai"
        model.focus = .draftHeard

        #expect(model.draftHint == .tab)
        model.addButtonTapped()
        #expect(model.focus == .draftWord)
        #expect(model.entries.count == 1)

        model.draftWord = " OpenAI "
        #expect(model.draftHint == .add(enabled: true))
        model.addButtonTapped()

        expectNoDifference(model.entries.map(\.word), ["OpenAI", "Petal"])
        expectNoDifference(model.entries.first?.soundsLike, "open ai")
        expectNoDifference([model.draftHeard, model.draftWord], ["", ""])
        #expect(model.focus == .draftHeard)
    }

    @Test
    func `on a saved row, command delete moves focus to the next row and command return goes to the draft`() {
        let model = DictionaryModel()
        let (first, second) = (DictionaryEntry.ID(UUID(10)), DictionaryEntry.ID(UUID(11)))
        model.$entries.withLock {
            $0 = [DictionaryEntry(id: first, word: "OpenAI"), DictionaryEntry(id: second, word: "Petal")]
        }
        model.focus = .word(first)

        model.deleteButtonTapped(first)
        #expect(model.focus == .heard(second))

        model[word: first] = "OpenAI"
        model[heard: first] = "open ai"
        expectNoDifference(model.entries.ids.elements, [second])

        model.draftHeard = "pedal"
        model.draftWord = "Petal"
        model.addButtonTapped()
        #expect(model.focus == .draftHeard)
        expectNoDifference(model.entries.ids.elements, [second])
    }

    @Test
    func `Reset History asks first, and only Delete All clears the history`() async {
        let deletions = LockIsolated(0)
        let model = withDependencies {
            $0.historyClient.deleteAll = { deletions.withValue { $0 += 1 } }
        } operation: {
            makeModel(with: historyEntry())
        }
        let settings = withDependencies(from: model) { SettingsViewModel(appModel: model) }

        settings.deleteAllHistoryButtonTapped()
        #expect(settings.destination == .alert(.deleteAllHistory))
        #expect(deletions.value == 0)

        await settings.alertButtonTapped(.deleteAllHistory)
        #expect(deletions.value == 1)
    }

    private func makeModel(with entry: TranscriptHistoryEntry? = nil) -> AppModel {
        let model = AppModel()
        model.$hasCompletedSetup.withLock { $0 = true }
        model.$historyRetentionMode.withLock { $0 = .both }
        if let entry {
            model.$transcriptHistoryDays.withLock { $0 = [TranscriptHistoryDay(day: "1970-01-02", entries: [entry])] }
        }
        return model
    }

    private func historyEntry() -> TranscriptHistoryEntry {
        TranscriptHistoryEntry(
            id: UUID(), timestamp: Date(timeIntervalSince1970: 86_400), modelID: ModelOption.defaultOption.rawValue,
            audioDurationSeconds: 10, audioRelativePath: "media/previous.m4a",
            variants: [TranscriptHistoryVariant(
                mode: "verbatim", transcriptionElapsedSeconds: 1, characterCount: 5,
                pasteResult: "pasted", transcriptRelativePath: "transcripts/previous.txt"
            )]
        )
    }
}
