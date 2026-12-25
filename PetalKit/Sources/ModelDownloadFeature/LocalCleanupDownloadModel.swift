import DownloadClient
import LocalCleanupClient
import Observation
import Shared

@MainActor
@Observable
public final class LocalCleanupDownloadModel {
    public var state: ModelDownloadState = .notDownloaded

    private var installed: Bool?

    @ObservationIgnored @Dependency(\.localCleanupClient) private var localCleanupClient
    @ObservationIgnored private var attempt = 0

    public init() {}

    public var sizeLabel: String { LocalCleanupClient.sizeLabel }

    /// Stays true during an update, because the old weights still work. `state` shows the update instead.
    public var isInstalled: Bool { installed ?? localCleanupClient.isDownloaded() }

    public func task() {
        guard !state.isActive else { return }
        refresh()
    }

    public func updateIfOutdated() async {
        installed = localCleanupClient.isDownloaded()
        guard !state.isActive, localCleanupClient.isOutdated() else { return }
        state = .notDownloaded
        await downloadButtonTapped()
    }

    public func downloadButtonTapped() async {
        guard !state.isActive, !state.isDownloaded else { return }
        attempt += 1
        let current = attempt
        state = .preparing
        do {
            try await localCleanupClient.download { [weak self] update in
                Task { @MainActor [weak self] in
                    guard let self, attempt == current, state.isActive else { return }
                    state = .downloading(update)
                }
            }
            installed = true
            guard attempt == current else { return }
            state = .downloaded
        } catch {
            installed = localCleanupClient.isDownloaded()
            guard attempt == current else { return }
            switch error {
            case DownloadClientFailure.cancelled, DownloadClientFailure.paused, is CancellationError:
                refresh()
            default:
                state = .failed(error.localizedDescription)
            }
        }
    }

    public func cancelButtonTapped() {
        guard state.isActive else { return }
        attempt += 1
        localCleanupClient.cancelDownload()
        refresh()
    }

    public func deleteButtonTapped() async {
        guard !state.isActive else { return }
        do {
            try await localCleanupClient.deleteModel()
            installed = false
            state = .notDownloaded
        } catch {
            installed = localCleanupClient.isDownloaded()
            state = .failed("\(CleanupModel.petalW1.displayName) could not be deleted: \(error.localizedDescription)")
        }
    }

    private func refresh() {
        let isDownloaded = localCleanupClient.isDownloaded()
        installed = isDownloaded
        state = isDownloaded ? .downloaded : .notDownloaded
    }
}
