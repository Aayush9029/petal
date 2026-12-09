import CoreGraphics
import Dependencies
import DependenciesMacros
import Foundation
import Shared

@DependencyClient
public struct ShortcutClient: Sendable {
    /// One stream for the life of the app. A second call replaces the first stream.
    public var events: @MainActor @Sendable () -> AsyncStream<ShortcutEvent> = { .finished }
    /// Makes the served shortcuts equal to `triggers`. Safe to call again with the same value, and retries anything that is not live.
    public var serve: @MainActor @Sendable (_ triggers: [ShortcutAction: ShortcutTrigger], _ accessibilityGranted: Bool) -> Void = { _, _ in }
    /// Counts the key-downs of the keyboard, also those that never reach Petal. A key-down that an app posts is not counted.
    public var systemKeyDownCount: @Sendable () -> UInt32 = { 0 }
}

/// For each action, every `pressed` is followed by exactly one `released` or one `abandoned` before the next `pressed`.
public enum ShortcutEvent: Equatable, Sendable {
    case pressed(ShortcutAction, at: Date)
    case released(ShortcutAction, at: Date)
    /// The press ended with no release. It became part of a chord, or its trigger is no longer served.
    case abandoned(ShortcutAction)
}

extension ShortcutClient: DependencyKey {
    public static var liveValue: Self {
        Self(
            events: { LiveShortcutEngine.shared.events() },
            serve: { LiveShortcutEngine.shared.serve($0, accessibilityGranted: $1) },
            systemKeyDownCount: { CGEventSource.counterForEventType(.hidSystemState, eventType: .keyDown) }
        )
    }
}

extension ShortcutClient: TestDependencyKey {
    public static var testValue: Self {
        Self(
            events: { .finished },
            serve: { _, _ in },
            systemKeyDownCount: { 0 }
        )
    }
}

public extension DependencyValues {
    var shortcutClient: ShortcutClient {
        get { self[ShortcutClient.self] }
        set { self[ShortcutClient.self] = newValue }
    }
}
