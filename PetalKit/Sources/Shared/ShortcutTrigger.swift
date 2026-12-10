import Carbon.HIToolbox
import Foundation

public struct KeyCode: RawRepresentable, Hashable, Sendable {
    public let rawValue: UInt16

    public init?(rawValue: UInt16) {
        // macOS reports Caps Lock as a change of modifier flags, never as a key-down.
        guard ModifierKey(keyCode: rawValue) == nil, rawValue != kVK_CapsLock else { return nil }
        self.rawValue = rawValue
    }

    /// macOS sets the Fn flag on this key's events whether or not Fn is held.
    public var isFnFlagged: Bool { Self.fnFlagged.contains(rawValue) }

    static let space = KeyCode(rawValue: UInt16(kVK_Space))!

    private static let fnFlagged = Set([
        kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10,
        kVK_F11, kVK_F12, kVK_F13, kVK_F14, kVK_F15, kVK_F16, kVK_F17, kVK_F18, kVK_F19, kVK_F20,
        kVK_LeftArrow, kVK_RightArrow, kVK_DownArrow, kVK_UpArrow,
        kVK_Home, kVK_End, kVK_PageUp, kVK_PageDown, kVK_ForwardDelete, kVK_Help, kVK_ANSI_KeypadClear,
    ].map(UInt16.init))
}

public enum ModifierKey: Hashable, Sendable, CaseIterable {
    case leftControl, rightControl, leftOption, rightOption, leftShift, rightShift, leftCommand, rightCommand, function

    public init?(keyCode: UInt16) {
        switch Int(keyCode) {
        case kVK_Control: self = .leftControl
        case kVK_RightControl: self = .rightControl
        case kVK_Option: self = .leftOption
        case kVK_RightOption: self = .rightOption
        case kVK_Shift: self = .leftShift
        case kVK_RightShift: self = .rightShift
        case kVK_Command: self = .leftCommand
        case kVK_RightCommand: self = .rightCommand
        case kVK_Function: self = .function
        default: return nil
        }
    }
}

public enum ModifierSide: String, Hashable, Sendable, Codable {
    case either, left, right
}

/// The modifiers a chord requires. A `nil` group must be up.
public struct ModifierSet: Hashable, Sendable, Codable {
    public var control, option, shift, command: ModifierSide?
    public var function: Bool

    public init(
        control: ModifierSide? = nil,
        option: ModifierSide? = nil,
        shift: ModifierSide? = nil,
        command: ModifierSide? = nil,
        function: Bool = false
    ) {
        self.control = control
        self.option = option
        self.shift = shift
        self.command = command
        self.function = function
    }

    enum CodingKeys: String, CodingKey, CaseIterable {
        case control, option, shift, command, function
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(rejectingKeysOutside: CodingKeys.self)
        control = try container.decodeIfPresent(ModifierSide.self, forKey: .control)
        option = try container.decodeIfPresent(ModifierSide.self, forKey: .option)
        shift = try container.decodeIfPresent(ModifierSide.self, forKey: .shift)
        command = try container.decodeIfPresent(ModifierSide.self, forKey: .command)
        function = try container.decodeIfPresent(Bool.self, forKey: .function) ?? false
    }

    var isEmpty: Bool { self == ModifierSet() }

    subscript(group: SidedModifier) -> ModifierSide? {
        get {
            switch group {
            case .control: control
            case .option: option
            case .shift: shift
            case .command: command
            }
        }
        set {
            switch group {
            case .control: control = newValue
            case .option: option = newValue
            case .shift: shift = newValue
            case .command: command = newValue
            }
        }
    }
}

public struct KeyChord: Hashable, Sendable {
    public let modifiers: ModifierSet
    public let key: KeyCode?

    /// Returns nil when both are empty. Drops `function` when the key is one macOS flags with Fn, so Fn-F13 and F13 are one chord.
    public init?(modifiers: ModifierSet, key: KeyCode?) {
        guard key != nil || !modifiers.isEmpty else { return nil }
        self.init(unchecked: modifiers, key: key)
    }

    public init(modifiers: ModifierSet, key: KeyCode) {
        self.init(unchecked: modifiers, key: key)
    }

    fileprivate init(unchecked modifiers: ModifierSet, key: KeyCode?) {
        var modifiers = modifiers
        if key?.isFnFlagged == true { modifiers.function = false }
        self.modifiers = modifiers
        self.key = key
    }
}

public enum SidedModifier: String, Hashable, Sendable, Codable, CaseIterable {
    case control, option, shift, command
}

public enum SingleKey: Hashable, Sendable {
    case modifier(SidedModifier, ModifierSide)
    case function
    case key(KeyCode)

    public var chord: KeyChord {
        switch self {
        case let .modifier(group, side):
            var modifiers = ModifierSet()
            modifiers[group] = side
            return KeyChord(unchecked: modifiers, key: nil)
        case .function:
            return KeyChord(unchecked: ModifierSet(function: true), key: nil)
        case let .key(code):
            return KeyChord(modifiers: ModifierSet(), key: code)
        }
    }
}

public enum ShortcutTrigger: Hashable, Sendable {
    case chord(KeyChord)
    case doubleTap(SingleKey)
}

public enum ShortcutSetting: Hashable, Sendable {
    case off
    case on(ShortcutTrigger)

    public var trigger: ShortcutTrigger? {
        if case let .on(trigger) = self { return trigger }
        return nil
    }
}

extension ShortcutSetting: RawRepresentable {
    public init?(rawValue: String) {
        guard let stored = try? JSONDecoder().decode(StoredShortcut.self, from: Data(rawValue.utf8)),
              let setting = stored.setting
        else { return nil }
        self = setting
    }

    public var rawValue: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return String(decoding: try! encoder.encode(StoredShortcut(self)), as: UTF8.self)
    }
}

public enum ShortcutAction: String, Hashable, Sendable, CaseIterable {
    case dictate
}

private struct StoredShortcut: Codable {
    enum Kind: String, Codable {
        case off, chord, doubleTap
    }

    enum CodingKeys: String, CodingKey, CaseIterable {
        case kind, modifiers, key
    }

    var kind: Kind
    var modifiers: ModifierSet?
    var key: UInt16?

    var setting: ShortcutSetting? {
        if let key, KeyCode(rawValue: key) == nil { return nil }
        let code = key.flatMap(KeyCode.init(rawValue:))
        switch kind {
        case .off:
            return modifiers == nil && key == nil ? .off : nil
        case .chord:
            return KeyChord(modifiers: modifiers ?? ModifierSet(), key: code).map { .on(.chord($0)) }
        case .doubleTap:
            return singleKey(code).map { .on(.doubleTap($0)) }
        }
    }

    private func singleKey(_ code: KeyCode?) -> SingleKey? {
        switch (code, modifiers) {
        case let (code?, nil):
            return .key(code)
        case let (nil, modifiers?):
            let held = SidedModifier.allCases.compactMap { group in modifiers[group].map { SingleKey.modifier(group, $0) } }
                + (modifiers.function ? [.function] : [])
            return held.count == 1 ? held[0] : nil
        default:
            return nil
        }
    }
}

extension StoredShortcut {
    init(from decoder: any Decoder) throws {
        let container = try decoder.container(rejectingKeysOutside: CodingKeys.self)
        kind = try container.decode(Kind.self, forKey: .kind)
        modifiers = try container.decodeIfPresent(ModifierSet.self, forKey: .modifiers)
        key = try container.decodeIfPresent(UInt16.self, forKey: .key)
    }

    init(_ setting: ShortcutSetting) {
        switch setting {
        case .off:
            self.init(kind: .off)
        case let .on(.chord(chord)):
            self.init(kind: .chord, modifiers: chord.modifiers, key: chord.key?.rawValue)
        case let .on(.doubleTap(.key(code))):
            self.init(kind: .doubleTap, key: code.rawValue)
        case let .on(.doubleTap(single)):
            self.init(kind: .doubleTap, modifiers: single.chord.modifiers)
        }
    }
}

private struct AnyCodingKey: CodingKey {
    var stringValue: String
    var intValue: Int? { nil }

    init(stringValue: String) { self.stringValue = stringValue }
    init?(intValue _: Int) { nil }
}

private extension Decoder {
    func container<Key: CodingKey & CaseIterable>(rejectingKeysOutside _: Key.Type) throws -> KeyedDecodingContainer<Key> {
        let known = Set(Key.allCases.map(\.stringValue))
        if let unknown = try container(keyedBy: AnyCodingKey.self).allKeys.first(where: { !known.contains($0.stringValue) }) {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(codingPath: codingPath + [unknown], debugDescription: "Unknown field")
            )
        }
        return try container(keyedBy: Key.self)
    }
}
