import AppKit
import KeyboardShortcuts
import Shared

public extension KeyboardShortcuts.Name {
    static let pasteLastTranscription = Self("pasteLastTranscription")
}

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
    func conflicts(with paste: KeyboardShortcuts.Shortcut) -> Bool {
        trigger.map { paste.fires(on: $0.onePress) } ?? false
    }
}

private extension ShortcutTrigger {
    var onePress: KeyChord {
        switch self {
        case let .chord(chord): chord
        case let .doubleTap(single): single.chord
        }
    }
}

private extension KeyboardShortcuts.Shortcut {
    func fires(on chord: KeyChord) -> Bool {
        guard let key = chord.key else { return false }
        return carbonKeyCode == Int(key.rawValue) && carbonModifiers == chord.modifiers.carbonModifiers
    }
}
