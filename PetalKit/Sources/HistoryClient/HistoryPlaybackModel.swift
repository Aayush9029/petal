import AVFAudio
import CoreGraphics
import Observation
import Shared

@MainActor
@Observable
public final class HistoryPlaybackModel {
    public private(set) var activeEntryID: UUID?
    private var isPlaying = false
    private var progress = 0.0
    public private(set) var waveforms: [UUID: [CGFloat]] = [:]

    @ObservationIgnored private var player: AVAudioPlayer?
    @ObservationIgnored private var progressTask: Task<Void, Never>?
    @ObservationIgnored @SharedReader(.transcriptHistoryDays) private var transcriptHistoryDays: [TranscriptHistoryDay]
    @ObservationIgnored private var loadingWaveforms = Set<UUID>()

    public init() {}

    public func loadWaveform(for entryID: UUID, audioURL: URL) async {
        guard waveforms[entryID] == nil, !loadingWaveforms.contains(entryID) else { return }
        loadingWaveforms.insert(entryID)
        defer { loadingWaveforms.remove(entryID) }

        let samples = await HistoryWaveformSampler.samples(from: audioURL)
        guard !Task.isCancelled, !samples.isEmpty else { return }
        waveforms[entryID] = samples
    }

    public func playButtonTapped(entryID: UUID, audioURL: URL) {
        if activeEntryID == entryID, let player {
            if player.isPlaying {
                player.pause()
                isPlaying = false
                progressTask?.cancel()
            } else {
                player.play()
                isPlaying = true
                startProgressUpdates()
            }
            return
        }

        startPlayback(entryID: entryID, audioURL: audioURL)
    }

    public func scrub(entryID: UUID, audioURL: URL, to fraction: Double) {
        if activeEntryID != entryID {
            startPlayback(entryID: entryID, audioURL: audioURL)
        }
        guard let player else { return }
        player.currentTime = max(0, min(1, fraction)) * player.duration
        progress = player.duration > 0 ? player.currentTime / player.duration : 0
    }

    public func progress(for entryID: UUID) -> Double {
        activeEntryID == entryID ? progress : 0
    }

    public func isPlaying(_ entryID: UUID) -> Bool {
        activeEntryID == entryID && isPlaying
    }

    public func historyEntryDeleted(_ entryID: UUID) {
        waveforms[entryID] = nil
        loadingWaveforms.remove(entryID)
        guard activeEntryID == entryID else { return }

        progressTask?.cancel()
        progressTask = nil
        player?.stop()
        player = nil
        activeEntryID = nil
        isPlaying = false
        progress = 0
    }

    private func startPlayback(entryID: UUID, audioURL: URL) {
        progressTask?.cancel()
        do {
            let player = try AVAudioPlayer(contentsOf: audioURL)
            player.prepareToPlay()
            player.play()
            self.player = player
            activeEntryID = entryID
            isPlaying = true
            progress = 0
            startProgressUpdates()
        } catch {
            player = nil
            activeEntryID = nil
            isPlaying = false
            progress = 0
        }
    }

    /// A recording can be deleted from Settings, from the menu bar, or by a retention change.
    private func isSaved(_ entryID: UUID) -> Bool {
        transcriptHistoryDays.contains { $0.entries[id: entryID]?.audioRelativePath != nil }
    }

    private func startProgressUpdates() {
        progressTask?.cancel()
        progressTask = Task { @MainActor [weak self] in
            let clock = ContinuousClock()
            while !Task.isCancelled {
                guard let self, let player = self.player, let activeEntryID = self.activeEntryID else { return }
                guard self.isSaved(activeEntryID) else { return self.historyEntryDeleted(activeEntryID) }
                self.progress = player.duration > 0 ? player.currentTime / player.duration : 0
                if !player.isPlaying {
                    self.isPlaying = false
                    if self.progress >= 0.995 {
                        self.progress = 0
                        player.currentTime = 0
                    }
                    return
                }
                try? await clock.sleep(for: .milliseconds(50))
            }
        }
    }

    deinit {
        progressTask?.cancel()
    }
}
