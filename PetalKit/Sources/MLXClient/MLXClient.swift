import Dependencies
import DependenciesMacros
import Foundation
import Shared

@DependencyClient
public struct MLXClient: Sendable {
    public var prepareModelIfNeeded: @Sendable (ModelOption) async throws -> Void
    public var keepWarm: @Sendable (ModelOption) async -> Void = { _ in }
    public var transcribe: @Sendable (URL, ModelOption) async throws -> String
    public var transcribeStream: @Sendable (AudioSampleStream, ModelOption, @escaping @Sendable (String) async -> Void) async throws -> String
    public var unloadModel: @Sendable () async -> Void
}

extension MLXClient: DependencyKey {
    public static var liveValue: Self {
        let runtime = SpeechModelCache()
        return Self(
            prepareModelIfNeeded: { _ = try await runtime.engine(for: $0) },
            keepWarm: { await runtime.keepWarmIfLoaded(for: $0) },
            transcribe: { url, model in
                let engine = try await runtime.engineUnlessCancelled(for: model)
                try Task.checkCancellation()
                return try await engine.transcribe(url)
            },
            transcribeStream: { audio, model, partial in
                let engine = try await runtime.engineUnlessCancelled(for: model)
                try Task.checkCancellation()
                return try await engine.transcribe(audio, onPartial: partial)
            },
            unloadModel: { await runtime.unload() }
        )
    }

    public static let testValue = Self()
}

public extension DependencyValues {
    var mlxClient: MLXClient {
        get { self[MLXClient.self] }
        set { self[MLXClient.self] = newValue }
    }
}

private actor SpeechModelCache {
    private var current: (model: ModelOption, task: Task<SpeechEngine, Error>)?
    private var loaded: (model: ModelOption, engine: SpeechEngine)?

    private var preparationFinished: Task<Void, Never>?

    func engine(for model: ModelOption) async throws -> SpeechEngine {
        if let current, current.model == model { return try await current.task.value }

        loaded = nil
        let previous = preparationFinished
        let previousEngine = current
        let task = Task {
            await previous?.value
            if let old = try? await previousEngine?.task.value {
                await old.releaseMemory()
            }
            return try await SpeechEngine(model: model)
        }
        // Serializing loads bounds peak memory when the user switches between large models.
        preparationFinished = Task { _ = await task.result }
        current = (model, task)
        do {
            let engine = try await task.value
            if current?.task == task { loaded = (model, engine) }
            return engine
        } catch {
            if current?.task == task { current = nil }
            throw error
        }
    }

    func keepWarmIfLoaded(for model: ModelOption) async {
        guard let loaded, loaded.model == model else { return }
        await loaded.engine.keepWarm()
    }

    /// A cold load can take many seconds. The caller stops waiting on cancel, and the shared load continues.
    nonisolated func engineUnlessCancelled(for model: ModelOption) async throws -> SpeechEngine {
        let (result, continuation) = AsyncThrowingStream<SpeechEngine, any Error>.makeStream()
        Task {
            do {
                continuation.yield(try await engine(for: model))
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
        for try await engine in result { return engine }
        throw CancellationError()
    }

    func unload() async {
        loaded = nil
        // A request that arrives during the release must not lose its new entry.
        let previous = current
        current = nil
        if let engine = try? await previous?.task.value {
            await engine.releaseMemory()
        }
    }
}
