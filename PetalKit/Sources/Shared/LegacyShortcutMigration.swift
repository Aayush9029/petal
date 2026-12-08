import Carbon.HIToolbox
import Dependencies
import Foundation

/// The push-to-talk values releases up to 2.11 stored, read raw so the migration never touches `KeyboardShortcuts.Name.pushToTalk`, whose initializer writes Option-Space.
struct LegacyShortcutDefaults: Hashable, Sendable {
    enum Combo: Hashable, Sendable {
        case absent
        case cleared
        case stored(String)
        case unreadable
    }

    var triggerMode: String?
    var doubleTapKey: Data?
    var combo: Combo
}

extension LegacyShortcutDefaults {
    init(_ store: UserDefaults) {
        triggerMode = store.object(forKey: "shortcut_trigger_mode") as? String
        doubleTapKey = store.data(forKey: "double_tap_key")
        combo = switch store.object(forKey: "KeyboardShortcuts_pushToTalk") {
        case nil: .absent
        case let json as String: .stored(json)
        case let enabled as Bool where !enabled: .cleared
        default: .unreadable
        }
    }
}

extension ShortcutSetting {
    static var legacyPushToTalk: Self {
        @Dependency(\.defaultAppStorage) var store
        return Self(legacy: LegacyShortcutDefaults(store))
    }

    init(legacy: LegacyShortcutDefaults) {
        self = switch legacy.triggerMode {
        case "doubleTap": Self.migrating(doubleTapKey: legacy.doubleTapKey)
        default: Self.migrating(combo: legacy.combo)
        }
    }

    private static let optionSpace = Self.on(.chord(KeyChord(modifiers: ModifierSet(option: .either), key: .space)))

    private static func migrating(combo: LegacyShortcutDefaults.Combo) -> Self {
        switch combo {
        case .absent:
            return .optionSpace
        case .cleared, .unreadable:
            return .off
        case let .stored(json):
            guard let shortcut = try? JSONDecoder().decode(LegacyCombo.self, from: Data(json.utf8)),
                  let key = UInt16(exactly: shortcut.carbonKeyCode).flatMap(KeyCode.init(rawValue:))
            else { return .off }
            let flags = shortcut.carbonModifiers
            let modifiers = ModifierSet(
                control: flags & controlKey != 0 ? .either : nil,
                option: flags & optionKey != 0 ? .either : nil,
                shift: flags & shiftKey != 0 ? .either : nil,
                command: flags & cmdKey != 0 ? .either : nil
            )
            return .on(.chord(KeyChord(modifiers: modifiers, key: key)))
        }
    }

    private static func migrating(doubleTapKey data: Data?) -> Self {
        guard let data,
              let stored = try? JSONDecoder().decode(LegacyDoubleTapKey.self, from: data),
              let code = UInt16(exactly: stored.keyCode)
        else { return .off }
        if let modifier = ModifierKey(keyCode: code) {
            return .on(.doubleTap(.eitherSide(of: modifier)))
        }
        // Caps Lock lands here. The legacy listener never fired on it.
        return KeyCode(rawValue: code).map { .on(.doubleTap(.key($0))) } ?? .off
    }
}

private struct LegacyCombo: Decodable {
    let carbonKeyCode: Int
    let carbonModifiers: Int
}

private struct LegacyDoubleTapKey: Decodable {
    let keyCode: Int
    let isModifier: Bool
}

private extension SingleKey {
    static func eitherSide(of modifier: ModifierKey) -> Self {
        switch modifier {
        case .leftControl, .rightControl: .modifier(.control, .either)
        case .leftOption, .rightOption: .modifier(.option, .either)
        case .leftShift, .rightShift: .modifier(.shift, .either)
        case .leftCommand, .rightCommand: .modifier(.command, .either)
        case .function: .function
        }
    }
}
