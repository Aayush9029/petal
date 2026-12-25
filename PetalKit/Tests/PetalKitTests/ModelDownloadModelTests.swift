import CustomDump
import Dependencies
import DependenciesTestSupport
import Foundation
import LocalCleanupClient
import Shared
import Testing
@testable import DownloadClient
@testable import ModelDownloadFeature

@Test
func modelHandlesPauseAndResumeAcrossRetries() async {
    let attempts = AttemptCounter()

    await withDependencies {
        $0.downloadClient.modelDirectoryURL = { _ in URL.temporaryDirectory }
        $0.downloadClient.downloadModel = { _, progress in
            let attempt = await attempts.next()
            if attempt == 1 {
                throw DownloadClientFailure.paused
            }
            progress(.init(fraction: 0.75, statusText: "Downloading model files... 75%", speedText: "9.0 MB/s"))
        }
    } operation: { @MainActor in
        let model = ModelDownloadModel()

        await model.downloadButtonTapped()
        #expect(model.state.is(\.paused))

        await model.resumeButtonTapped()
        expectNoDifference(model.state, .downloaded)
        #expect(await attempts.current() == 2)
    }
}

@Test
func `cancelling a paused download removes that model's partial files, before a retry starts`() async throws {
    let transfer = AsyncGate()
    let events = LockIsolated<[String]>([])
    let paused = Task { @MainActor in
        try? await ModelTransfer.speech.run(progress: { _ in }) { _ in
            await transfer.wait()
            events.withValue { $0.append("paused transfer ended") }
        }
    }
    await transfer.waitUntilWaiting()

    try await withDependencies {
        $0.downloadClient.modelDirectoryURL = { _ in nil }
        $0.downloadClient.downloadModel = { _, _ in throw DownloadClientFailure.paused }
        $0.downloadClient.cancelDownload = { option in
            ModelTransfer.speech.discard { events.withValue { $0.append("removed \(option?.rawValue ?? "nothing")") } }
        }
    } operation: { @MainActor in
        let model = ModelDownloadModel()
        await model.downloadModel(.whisperLargeV3Turbo)
        #expect(model.state.is(\.paused))
        model.cancelButtonTapped()
        let retry = Task { @MainActor in
            try await ModelTransfer.speech.run(progress: { _ in }) { _ in events.withValue { $0.append("retry") } }
        }
        await transfer.open()
        try await retry.value
    }
    await paused.value

    expectNoDifference(events.value, ["paused transfer ended", "removed whisper-large-v3-turbo", "retry"])
}

@Test
func lateProgressAndCompletionFromACancelledDownloadCannotReplaceItsRetry() async {
    let first = AsyncGate()
    let retry = AsyncGate()
    let attempts = AttemptCounter()

    await withDependencies {
        $0.downloadClient.modelDirectoryURL = { _ in nil }
        $0.downloadClient.cancelDownload = { _ in }
        $0.downloadClient.downloadModel = { _, progress in
            if await attempts.next() == 1 {
                await first.wait()
                progress(.init(fraction: 0.8, statusText: "Old transfer"))
                throw DownloadClientFailure.cancelled
            }
            await retry.wait()
        }
    } operation: { @MainActor in
        let model = ModelDownloadModel()
        model.$selectedModelID.withLock { $0 = ModelOption.defaultOption.rawValue }
        var completions: [ModelOption] = []
        model.onDownloadCompleted = { completions.append($0) }
        let cancelled = Task { await model.downloadModel(.parakeetUnified06B) }
        await first.waitUntilWaiting()
        model.cancelButtonTapped()
        let replacement = Task { await model.downloadModel(.nemotronUnified06B) }
        await retry.waitUntilWaiting()

        await first.open()
        await cancelled.value
        expectNoDifference(model.state, .preparing)
        #expect(model.downloadingModelOption == .nemotronUnified06B)

        await retry.open()
        await replacement.value
        expectNoDifference(completions, [.nemotronUnified06B])
        expectNoDifference(model.state, .notDownloaded)
    }
}

@Test
func queuedModelsDownloadInOrderAfterTheCurrentOneAndAfterACancel() async {
    let gates: [ModelOption: AsyncGate] = [.parakeetUnified06B: AsyncGate(), .nemotronUnified06B: AsyncGate(), .whisperLargeV3Turbo: AsyncGate()]

    await withDependencies {
        $0.downloadClient.modelDirectoryURL = { _ in nil }
        $0.downloadClient.cancelDownload = { _ in }
        $0.downloadClient.downloadModel = { option, _ in await gates[option]?.wait() }
    } operation: { @MainActor in
        let model = ModelDownloadModel()
        model.$selectedModelID.withLock { $0 = ModelOption.defaultOption.rawValue }
        let first = Task { await model.downloadModel(.parakeetUnified06B) }
        await gates[.parakeetUnified06B]!.waitUntilWaiting()
        model.toggleQueued(.mini3b8bit)
        model.toggleQueued(.nemotronUnified06B)
        model.toggleQueued(.whisperLargeV3Turbo)
        model.toggleQueued(.mini3b8bit)

        await gates[.parakeetUnified06B]!.open()
        await first.value
        await gates[.nemotronUnified06B]!.waitUntilWaiting()
        #expect(model.downloadingModelOption == .nemotronUnified06B)

        model.cancelButtonTapped()
        await gates[.whisperLargeV3Turbo]!.waitUntilWaiting()
        #expect(model.downloadingModelOption == .whisperLargeV3Turbo)
        #expect(model.queuedModelOptions.isEmpty)
        await gates[.nemotronUnified06B]!.open()
        await gates[.whisperLargeV3Turbo]!.open()
    }
}

@Test
func modelTransitionsToFailedStateForTypedFailures() async {
    await withDependencies {
        $0.downloadClient.modelDirectoryURL = { _ in nil }
        $0.downloadClient.downloadModel = { _, _ in
            throw DownloadClientFailure.failed("network failure")
        }
    } operation: { @MainActor in
        let model = ModelDownloadModel()
        model.$selectedModelID.withLock { $0 = ModelOption.defaultOption.rawValue }
        await model.downloadButtonTapped()

        expectNoDifference(model.state, .failed("network failure"))
        expectNoDifference(model.lastError, "network failure")
        #expect(!model.state.isActive)
    }
}

@Test
func deletingModelMarksOptionUnavailableUntilDeletionFinishes() async {
    let gate = AsyncGate()

    await withDependencies {
        $0.downloadClient.modelDirectoryURL = { _ in URL.temporaryDirectory }
        $0.downloadClient.deleteModel = { _ in
            await gate.wait()
        }
    } operation: { @MainActor in
        let model = ModelDownloadModel()
        model.$selectedModelID.withLock { $0 = ModelOption.whisperLargeV3Turbo.rawValue }
        model.state = .downloaded

        let deleteTask = Task {
            await model.deleteModel(.whisperLargeV3Turbo)
        }

        await gate.waitUntilWaiting()
        #expect(model.isDeletingModel(.whisperLargeV3Turbo))
        #expect(!model.isModelDownloaded(.whisperLargeV3Turbo))
        expectNoDifference(model.state, .notDownloaded)

        await gate.open()
        await deleteTask.value

        #expect(!model.isDeletingModel(.whisperLargeV3Turbo))
        expectNoDifference(model.lastError, nil)
    }
}

@Test
func installedModelsFollowDownloadsAndDeletesWithoutReadingTheDiskAgain() async {
    let onDisk = LockIsolated<Set<ModelOption>>([.whisperLargeV3Turbo])
    let diskChecks = LockIsolated(0)

    await withDependencies {
        $0.downloadClient.modelDirectoryURL = { option in
            diskChecks.withValue { $0 += 1 }
            return onDisk.value.contains(option) ? URL.temporaryDirectory : nil
        }
        $0.downloadClient.downloadModel = { option, _ in onDisk.withValue { _ = $0.insert(option) } }
        $0.downloadClient.deleteModel = { option in onDisk.withValue { _ = $0.remove(option) } }
    } operation: { @MainActor in
        let model = ModelDownloadModel()
        @MainActor func installed() -> Set<ModelOption> {
            Set(ModelOption.allCases.filter { $0.requiresDownload && model.isModelDownloaded($0) })
        }
        model.task()
        let checksAfterTask = diskChecks.value
        expectNoDifference(installed(), [.whisperLargeV3Turbo])
        #expect(diskChecks.value == checksAfterTask)

        await model.downloadModel(.qwen3ASR17B8bit)
        expectNoDifference(installed(), [.whisperLargeV3Turbo, .qwen3ASR17B8bit])

        await model.deleteModel(.whisperLargeV3Turbo)
        expectNoDifference(installed(), [.qwen3ASR17B8bit])

        onDisk.setValue([])
        model.task()
        expectNoDifference(installed(), [])
    }
}

@Test
func aFailedDownloadDoesNotTakeTheStateOfTheNextSelectedModel() async {
    await withDependencies {
        $0.downloadClient.modelDirectoryURL = { $0 == .parakeetTDTCTC110M ? URL.temporaryDirectory : nil }
        $0.downloadClient.downloadModel = { _, _ in throw DownloadClientFailure.failed("network failure") }
    } operation: { @MainActor in
        let model = ModelDownloadModel()
        await model.downloadModel(.qwen3ASR17B8bit)
        #expect(model.downloadingModelOption == .qwen3ASR17B8bit)

        model.$selectedModelID.withLock { $0 = ModelOption.parakeetTDTCTC110M.rawValue }
        model.selectedModelChanged()
        expectNoDifference(model.state, .downloaded)
        #expect(model.downloadingModelOption == nil)
    }
}

@Test
func cleanupModelStaysInstalledWhileItUpdates() async {
    let onDisk = LockIsolated(true)
    let gate = AsyncGate()

    await withDependencies {
        $0.localCleanupClient.isDownloaded = { onDisk.value }
        $0.localCleanupClient.isOutdated = { true }
        $0.localCleanupClient.download = { _ in await gate.wait() }
        $0.localCleanupClient.deleteModel = { onDisk.setValue(false) }
    } operation: { @MainActor in
        let model = LocalCleanupDownloadModel()
        let update = Task { await model.updateIfOutdated() }
        await gate.waitUntilWaiting()
        #expect(model.isInstalled)
        #expect(!model.state.isDownloaded)

        await gate.open()
        await update.value
        #expect(model.state.isDownloaded)

        await model.deleteButtonTapped()
        #expect(!model.isInstalled)
    }
}

private actor AttemptCounter {
    private var value = 0

    func next() -> Int {
        value += 1
        return value
    }

    func current() -> Int {
        value
    }
}
