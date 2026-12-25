import AVFoundation
import DependenciesTestSupport
import Foundation
import Shared
import Testing
@testable import HistoryClient

extension HistoryFolderSuite {
    @MainActor
    @Suite("History audio persistence", .dependencies)
    struct HistoryAudioPersistenceTests {
        @Shared(.transcriptHistoryDays) var days
        @Shared(.historyRetentionMode) var retentionMode
        @Shared(.compressHistoryAudio) var compressesAudio
        let history = HistoryClient.liveValue

        var entries: [TranscriptHistoryEntry] { days.flatMap(\.entries) }

        @Test
        func compressionMakesASmallerAACFile() async throws {
            let input = try writeAudioFixture(durationSeconds: 20)
            defer {
                try? FileManager.default.removeItem(at: input)
                await history.deleteAll()
            }

            var files: [URL] = []
            for isCompressed in [false, true] {
                $compressesAudio.withLock { $0 = isCompressed }
                let recording = recording(audioURL: input)
                #expect(await history.save(recording, [.verbatim("words")], nil))
                let entry = try #require(entries.first { $0.id == recording.id })
                files.append(try #require(history.historyAudioURL(entry.audioRelativePath)))
            }

            for file in files {
                #expect(file.pathExtension == "m4a")
                let audio = try AVAudioFile(forReading: file)
                #expect(audio.fileFormat.streamDescription.pointee.mFormatID == kAudioFormatMPEG4AAC)
                #expect(audio.length > 0)
            }
            #expect(try fileSize(of: files[1]) < fileSize(of: files[0]))
        }

        @Test
        func sessionsThatFinishInTheSameSecondKeepIndependentArtifacts() async throws {
            let input = try writeAudioFixture(durationSeconds: 2)
            defer {
                try? FileManager.default.removeItem(at: input)
                await history.deleteAll()
            }
            let timestamp = Date()
            for text in ["first take", "second take"] {
                #expect(await history.save(recording(audioURL: input, timestamp: timestamp), [.verbatim(text)], nil))
            }

            let first = try #require(entries.first { history.transcriptText($0.preferredTranscriptRelativePath) == "first take" })
            let second = try #require(entries.first { history.transcriptText($0.preferredTranscriptRelativePath) == "second take" })
            #expect(history.historyAudioURL(first.audioRelativePath) != nil)
            await history.deleteEntries([first.id])
            #expect(entries.map(\.id) == [second.id])
            #expect(history.historyAudioURL(first.audioRelativePath) == nil)
            #expect(history.transcriptText(first.preferredTranscriptRelativePath) == nil)
            #expect(history.historyAudioURL(second.audioRelativePath) != nil)
            #expect(history.transcriptText(second.preferredTranscriptRelativePath) == "second take")
        }

        @Test
        func enablingTranscriptsKeepsExistingAudioOnlyRecordingsAndTheirSharedFiles() async throws {
            let input = try writeAudioFixture(durationSeconds: 2)
            defer {
                try? FileManager.default.removeItem(at: input)
                await history.deleteAll()
            }
            $retentionMode.withLock { $0 = .audio }
            #expect(await history.save(recording(audioURL: input), [.verbatim("")], nil))
            let first = try #require(entries.first)
            let audio = try #require(history.historyAudioURL(first.audioRelativePath))
            var second = first
            second.id = UUID()
            $days.withLock { _ = $0[0].entries.append(second) }

            $retentionMode.withLock { $0 = .both }
            await history.applyRetention()
            #expect(Set(entries.map(\.id)) == [first.id, second.id])
            await history.deleteEntries([first.id])
            #expect(entries.map(\.id) == [second.id])
            #expect(history.historyAudioURL(second.audioRelativePath) == audio)
            await history.deleteEntries([second.id])
            #expect(days.isEmpty)
            #expect(!FileManager.default.fileExists(atPath: audio.path))
        }

        @Test
        func transcribingAgainReplacesTheTextsAndKeepsTheAudio() async throws {
            let input = try writeAudioFixture(durationSeconds: 2)
            defer {
                try? FileManager.default.removeItem(at: input)
                await history.deleteAll()
            }
            var recording = recording(audioURL: input)
            recording.app = FocusedApp(app: .mail)
            let cleaned = HistoryText(mode: "smart", text: "Clean.", pasteResult: "pasted")
            let original = HistoryText(mode: TranscriptHistoryVariant.originalMode, text: "um clean", pasteResult: "skipped")
            #expect(await history.save(recording, [cleaned, original], nil))
            let before = try #require(entries.first)

            #expect(await history.save(recording, [.verbatim("again")], before))

            let after = try #require(entries.first)
            #expect(entries.count == 1)
            #expect(after.variants.ids.elements == ["verbatim"])
            #expect(after.app == FocusedApp(app: .mail))
            #expect(after.audioRelativePath == before.audioRelativePath)
            #expect(history.historyAudioURL(after.audioRelativePath) != nil)
            #expect(try storedFiles(in: "transcripts").count == 1)
        }

        @Test
        func aSaveThatCannotFinishLeavesTheHistoryAndNoFiles() async throws {
            let unwritable = HistoryText(mode: String(repeating: "x", count: 300), text: "raw", pasteResult: "skipped")
            defer { await history.deleteAll() }
            $retentionMode.withLock { $0 = .transcripts }
            let recording = recording(audioURL: URL.temporaryDirectory)
            #expect(await history.save(recording, [.verbatim("first")], nil))
            let saved = try #require(entries.first)

            #expect(await !history.save(recording, [.verbatim("second"), unwritable], saved))
            #expect(entries == [saved])
            #expect(try storedFiles(in: "transcripts").count == 1)

            await history.deleteEntries([saved.id])
            #expect(await !history.save(recording, [.verbatim("late")], saved))
            #expect(days.isEmpty)
            #expect(try storedFiles(in: "transcripts").isEmpty)
        }

        @Test
        func historyDoesNotCapEntriesWithinADay() async throws {
            defer { await history.deleteAll() }
            $retentionMode.withLock { $0 = .transcripts }
            let noon = try #require(Calendar.current.date(from: DateComponents(year: 2024, month: 6, day: 1, hour: 12)))
            for index in 0 ..< 250 {
                let recording = recording(audioURL: URL.temporaryDirectory, timestamp: noon.addingTimeInterval(Double(index)))
                #expect(await history.save(recording, [.verbatim("Transcript \(index)")], nil))
            }

            #expect(days.count == 1)
            #expect(days.first?.entries.count == 250)
        }

        @Test(.timeLimit(.minutes(1)))
        func `playback stops when its recording is deleted anywhere in the app`() async throws {
            let input = try writeAudioFixture(durationSeconds: 2)
            defer {
                try? FileManager.default.removeItem(at: input)
                await history.deleteAll()
            }
            #expect(await history.save(recording(audioURL: input), [.verbatim("words")], nil))
            let entry = try #require(entries.first)
            let playback = HistoryPlaybackModel()
            playback.playButtonTapped(entryID: entry.id, audioURL: try writeSilence())
            #expect(playback.activeEntryID == entry.id)

            await history.deleteMediaOnly()

            while playback.activeEntryID != nil, !Task.isCancelled { await Task.yield() }
            #expect(!playback.isPlaying(entry.id))
        }

        private func recording(audioURL: URL, timestamp: Date = Date()) -> HistoryRecording {
            HistoryRecording(
                id: UUID(), audioURL: audioURL, modelID: "test-model", timestamp: timestamp,
                duration: 2, elapsed: 1, app: nil
            )
        }

        private func storedFiles(in folder: String) throws -> [String] {
            try FileManager.default.contentsOfDirectory(
                atPath: URL(filePath: history.historyDirectoryPath()).appending(path: folder).path
            )
        }
    }
}

private extension HistoryText {
    static func verbatim(_ text: String) -> Self {
        Self(mode: "verbatim", text: text, pasteResult: "pasted")
    }
}

private func writeSilence() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appending(path: "history-silence-\(UUID().uuidString).wav")
    let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1))
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 441_000))
    buffer.frameLength = buffer.frameCapacity
    try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer)
    return url
}

private func writeAudioFixture(durationSeconds: Double) throws -> URL {
    let sampleRate = 44_100.0
    let frameCount = Int(sampleRate * durationSeconds)
    let samples = makeSpeechLikeSamples(count: frameCount, sampleRate: sampleRate)

    let url = FileManager.default.temporaryDirectory
        .appending(path: "history-audio-fixture-\(UUID().uuidString).wav")

    guard let format = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: sampleRate,
        channels: 1,
        interleaved: false
    ) else {
        throw HistoryAudioPersistenceTestError.invalidFormat
    }

    guard let buffer = AVAudioPCMBuffer(
        pcmFormat: format,
        frameCapacity: AVAudioFrameCount(samples.count)
    ) else {
        throw HistoryAudioPersistenceTestError.bufferCreationFailed
    }

    buffer.frameLength = AVAudioFrameCount(samples.count)
    guard let channelData = buffer.floatChannelData?[0] else {
        throw HistoryAudioPersistenceTestError.bufferCreationFailed
    }

    for (index, sample) in samples.enumerated() {
        channelData[index] = sample
    }

    let file = try AVAudioFile(forWriting: url, settings: format.settings)
    try file.write(from: buffer)
    return url
}

private func makeSpeechLikeSamples(count: Int, sampleRate: Double) -> [Float] {
    var samples: [Float] = []
    samples.reserveCapacity(count)

    var seed: UInt64 = 0xA57C_9E23_11D4_5B7A

    for index in 0..<count {
        let time = Double(index) / sampleRate

        seed = seed &* 6364136223846793005 &+ 1
        let noiseComponent = Float((Double((seed >> 33) & 0xFFFF) / Double(0xFFFF)) - 0.5) * 0.05

        let envelope = Float((sin(2 * .pi * 1.9 * time) + 1) * 0.5)
        let voicedComponent =
            0.55 * sin(2 * .pi * 165 * time) +
            0.28 * sin(2 * .pi * 330 * time) +
            0.17 * sin(2 * .pi * 510 * time)

        let sample = Float(voicedComponent) * (0.2 + (0.8 * envelope)) + noiseComponent
        samples.append(max(-1, min(1, sample)))
    }

    return samples
}

private func fileSize(of url: URL) throws -> Int64 {
    let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
    return attributes[.size] as? Int64 ?? 0
}

private enum HistoryAudioPersistenceTestError: Error {
    case invalidFormat
    case bufferCreationFailed
}
