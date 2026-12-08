import AppKit
import Dependencies
import DependenciesMacros
import KeyboardShortcuts

@DependencyClient
public struct PasteShortcutClient: Sendable {
    public var current: @MainActor @Sendable () -> KeyboardShortcuts.Shortcut? = { nil }
    public var revoke: @MainActor @Sendable () -> Void
    public var setEnabled: @MainActor @Sendable (_ isEnabled: Bool) -> Void
}

public extension PasteShortcutClient {
    /// Carbon registers a hot key once in a process, so the paste shortcut gives up its keys when the dictation shortcut takes them.
    @MainActor
    func yield(to dictation: ShortcutSetting) {
        guard let paste = current(), dictation.conflicts(with: paste) else { return }
        revoke()
    }
}

extension PasteShortcutClient: DependencyKey {
    public static let liveValue = Self(
        current: { KeyboardShortcuts.getShortcut(for: .pasteLastTranscription) },
        revoke: {
            KeyboardShortcuts.setShortcut(nil, for: .pasteLastTranscription)
            NSSound.beep()
        },
        setEnabled: { isEnabled in
            if isEnabled {
                KeyboardShortcuts.enable(.pasteLastTranscription)
            } else {
                KeyboardShortcuts.disable(.pasteLastTranscription)
            }
        }
    )

    public static let testValue = Self(current: { nil }, revoke: {}, setEnabled: { _ in })
}

public extension DependencyValues {
    var pasteShortcut: PasteShortcutClient {
        get { self[PasteShortcutClient.self] }
        set { self[PasteShortcutClient.self] = newValue }
    }
}

extension ShortcutSetting {
    func conflicts(with shortcut: KeyboardShortcuts.Shortcut) -> Bool {
        guard case let .hotKey(keyCode, modifiers)? = trigger?.route else { return false }
        return KeyboardShortcuts.Shortcut(carbonKeyCode: keyCode, carbonModifiers: modifiers) == shortcut
    }
}
