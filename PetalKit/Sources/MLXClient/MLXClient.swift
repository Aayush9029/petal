import Dependencies
import DependenciesMacros
import Foundation
import Shared
import Synchronization

@DependencyClient
public struct MLXClient: Sendable {
    public var prepareModelIfNeeded: @Sendable (ModelOption) async throws -> Void
    public var transcribe: @Sendable (URL, ModelOption) async throws -> String
    package var transcribeSamples: (@Sendable ([Float], ModelOption) async throws -> String)?
    public var transcribeStream: @Sendable (AudioSampleStream, ModelOption, @escaping @Sendable (String) async -> Void) async throws -> String
    public var unloadModel: @Sendable () async -> Void
}

extension MLXClient: DependencyKey {
    public static var liveValue: Self {
        let runtime = SpeechModelCache()
        return Self(
            prepareModelIfNeeded: { _ = try await runtime.engine(for: $0) },
            transcribe: { url, model in
                let engine = try await runtime.engine(for: model)
                try Task.checkCancellation()
                return try await engine.transcribe(url)
            },
            transcribeSamples: { samples, model in
                let engine = try await runtime.engine(for: model)
                try Task.checkCancellation()
                return try await engine.transcribe(samples)
            },
            transcribeStream: { audio, model, partial in
                let engine = try await runtime.engine(for: model)
                try Task.checkCancellation()
                return try await engine.transcribe(audio, onPartial: partial)
            },
            unloadModel: { runtime.unload() }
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

private final class SpeechModelCache: Sendable {
    private struct State: Sendable {
        var current: (model: ModelOption, task: Task<SpeechEngine, Error>)?
        var preparationFinished: Task<Void, Never>?
    }

    private let state = Mutex(State())

    func engine(for model: ModelOption) async throws -> SpeechEngine {
        let task: Task<SpeechEngine, Error> = state.withLock { state in
            if let current = state.current, current.model == model {
                return current.task
            }
            let previous = state.preparationFinished
            let newTask = Task {
                await previous?.value
                return try await SpeechEngine(model: model)
            }
            // Serializing loads bounds peak memory when the user switches between large models.
            state.preparationFinished = Task { _ = await newTask.result }
            state.current = (model, newTask)
            return newTask
        }
        do {
            return try await task.value
        } catch {
            state.withLock { state in
                if state.current?.task == task { state.current = nil }
            }
            throw error
        }
    }

    func unload() {
        state.withLock { $0.current = nil }
    }
}
