import Carbon.HIToolbox
import Shared

public enum ShortcutRoute: Hashable, Sendable {
    /// A Carbon hot key. It needs no permission and works while Secure Input is on.
    case hotKey(carbonKeyCode: Int, carbonModifiers: Int)
    case eventTap
}

public extension ShortcutTrigger {
    var route: ShortcutRoute {
        guard case let .chord(chord) = self, let key = chord.key, !chord.modifiers.function,
              SidedModifier.allCases.allSatisfy({ chord.modifiers[$0] ?? .either == .either })
        else { return .eventTap }
        return .hotKey(carbonKeyCode: Int(key.rawValue), carbonModifiers: chord.modifiers.carbonModifiers)
    }
}

extension ModifierSet {
    /// The four groups as Carbon flags. Carbon has no sides and no Fn.
    var carbonModifiers: Int {
        [(SidedModifier.control, controlKey), (.option, optionKey), (.shift, shiftKey), (.command, cmdKey)]
            .reduce(0) { flags, group in self[group.0] == nil ? flags : flags | group.1 }
    }
}
