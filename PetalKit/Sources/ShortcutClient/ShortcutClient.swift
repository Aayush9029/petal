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
    /// The keys down on the keyboard now, modifiers apart, whichever app gets their events. A key that an app posts is not down here.
    public var keysDown: @Sendable () -> Set<KeyCode> = { [] }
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
            keysDown: { KeyCode.down { CGEventSource.keyState(.hidSystemState, key: $0) } }
        )
    }
}

extension ShortcutClient: TestDependencyKey {
    public static var testValue: Self {
        Self(
            events: { .finished },
            serve: { _, _ in },
            keysDown: { [] }
        )
    }
}

extension KeyCode {
    static func down(where isDown: (CGKeyCode) -> Bool) -> Set<KeyCode> {
        Set(all.filter { isDown($0.rawValue) })
    }

    private static let all = (0 ... 255).compactMap(KeyCode.init(rawValue:))
}

public extension DependencyValues {
    var shortcutClient: ShortcutClient {
        get { self[ShortcutClient.self] }
        set { self[ShortcutClient.self] = newValue }
    }
}
