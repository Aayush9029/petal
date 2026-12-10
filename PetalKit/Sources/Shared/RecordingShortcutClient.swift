import AppKit
import Carbon.HIToolbox
import Dependencies
import DependenciesMacros
import KeyboardShortcuts
import Sharing

@DependencyClient
public struct RecordingShortcutClient: Sendable {
    public var current: @MainActor @Sendable () -> RecordedShortcut = { .unconfigured }
    public var record: @MainActor @Sendable (RecordedShortcut) -> Void
    public var resolvePasteConflict: @MainActor @Sendable () -> Void
}

extension RecordingShortcutClient: DependencyKey {
    public static let liveValue = Self(
        current: {
            @SharedReader(.pushToTalkShortcut) var setting
            return RecordedShortcut(setting)
        },
        record: { shortcut in
            @Shared(.pushToTalkShortcut) var setting
            $setting.withLock { $0 = ShortcutSetting(shortcut) }
        },
        resolvePasteConflict: {
            @SharedReader(.pushToTalkShortcut) var setting
            guard let paste = KeyboardShortcuts.getShortcut(for: .pasteLastTranscription),
                  setting.conflicts(with: paste)
            else { return }
            KeyboardShortcuts.setShortcut(nil, for: .pasteLastTranscription)
            NSSound.beep()
        }
    )

    public static let testValue = Self()
}

public extension DependencyValues {
    var recordingShortcut: RecordingShortcutClient {
        get { self[RecordingShortcutClient.self] }
        set { self[RecordingShortcutClient.self] = newValue }
    }
}

extension ShortcutSetting {
    init(_ recorded: RecordedShortcut) {
        self = switch recorded {
        case .unconfigured:
            .off
        case let .singleKey(keyCode, _, _):
            SingleKey(legacyKeyCode: keyCode).map { .on(.doubleTap($0)) } ?? .off
        case let .combo(keyCode, carbonModifiers, _):
            KeyChord(carbonKeyCode: keyCode, carbonModifiers: carbonModifiers).map { .on(.chord($0)) } ?? .off
        }
    }

    func conflicts(with shortcut: KeyboardShortcuts.Shortcut) -> Bool {
        guard case let .hotKey(keyCode, modifiers)? = trigger?.route else { return false }
        return KeyboardShortcuts.Shortcut(carbonKeyCode: keyCode, carbonModifiers: modifiers) == shortcut
    }
}

extension RecordedShortcut {
    @MainActor
    init(_ setting: ShortcutSetting) {
        switch setting.trigger {
        case nil:
            self = .unconfigured
        case let .doubleTap(single)?:
            guard let (keyCode, isModifier) = single.legacyKey else {
                self = .unconfigured
                return
            }
            let displayName = DoubleTapKey(keyCode: keyCode, isModifier: isModifier).displayName
            self = .singleKey(keyCode: keyCode, isModifier: isModifier, displayName: displayName)
        case let trigger?:
            guard case let .hotKey(keyCode, modifiers) = trigger.route else {
                self = .unconfigured
                return
            }
            let combo = KeyboardShortcuts.Shortcut(carbonKeyCode: keyCode, carbonModifiers: modifiers)
            var names: [String] = []
            if combo.modifiers.contains(.control) { names.append("⌃") }
            if combo.modifiers.contains(.option) { names.append("⌥") }
            if combo.modifiers.contains(.command) { names.append("⌘") }
            names.append(combo.keyToCharacter()?.capitalized ?? "Key \(keyCode)")
            self = .combo(keyCode: keyCode, carbonModifiers: modifiers, displayNames: names)
        }
    }
}

private extension SingleKey {
    var legacyKey: (keyCode: Int, isModifier: Bool)? {
        switch self {
        case let .key(code): (Int(code.rawValue), false)
        case .function: (kVK_Function, true)
        case .modifier(.control, .either): (kVK_Control, true)
        case .modifier(.option, .either): (kVK_Option, true)
        case .modifier(.shift, .either): (kVK_Shift, true)
        case .modifier(.command, .either): (kVK_Command, true)
        case .modifier: nil
        }
    }
}
