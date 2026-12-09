import AppKit
import Dependencies
import DependenciesMacros
import KeyboardShortcuts

@DependencyClient
public struct PasteShortcutClient: Sendable {
    public var current: @MainActor @Sendable () -> KeyboardShortcuts.Shortcut? = { nil }
    public var revokeAndBeep: @MainActor @Sendable () -> Void
    public var setEnabled: @MainActor @Sendable (_ isEnabled: Bool) -> Void
}

public extension PasteShortcutClient {
    /// Carbon registers a hot key once in a process, so the paste shortcut gives up its keys when the dictation shortcut takes them.
    @MainActor
    func yield(to dictation: ShortcutSetting) {
        guard let paste = current(), dictation.conflicts(with: paste) else { return }
        revokeAndBeep()
    }
}

extension PasteShortcutClient: DependencyKey {
    public static let liveValue = Self(
        current: { KeyboardShortcuts.getShortcut(for: .pasteLastTranscription) },
        revokeAndBeep: {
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

    public static let testValue = Self(current: { nil }, revokeAndBeep: {}, setEnabled: { _ in })
}

public extension DependencyValues {
    var pasteShortcut: PasteShortcutClient {
        get { self[PasteShortcutClient.self] }
        set { self[PasteShortcutClient.self] = newValue }
    }
}

extension ShortcutSetting {
    /// The paste hot key fires on its key with its modifier groups on either side, whatever Fn does, so it fires on every
    /// press of a dictation chord or double-tap with that key and those groups.
    func conflicts(with shortcut: KeyboardShortcuts.Shortcut) -> Bool {
        let chord: KeyChord? = switch trigger {
        case let .chord(chord)?: chord
        case let .doubleTap(single)?: single.chord
        case nil: nil
        }
        guard let chord, let key = chord.key else { return false }
        return Int(key.rawValue) == shortcut.carbonKeyCode && chord.modifiers.carbonModifiers == shortcut.carbonModifiers
    }
}
