import Carbon.HIToolbox

public enum ShortcutRoute: Hashable, Sendable {
    /// A Carbon hot key. It needs no permission and works while Secure Input is on.
    case hotKey(carbonKeyCode: Int, carbonModifiers: Int)
    case eventTap
}

public extension ShortcutTrigger {
    var route: ShortcutRoute {
        guard case let .chord(chord) = self, let key = chord.key, !chord.modifiers.function else { return .eventTap }
        var carbonModifiers = 0
        for (group, flag) in [(SidedModifier.control, controlKey), (.option, optionKey), (.shift, shiftKey), (.command, cmdKey)] {
            switch chord.modifiers[group] {
            case nil: continue
            case .either: carbonModifiers |= flag
            case .left, .right: return .eventTap
            }
        }
        return .hotKey(carbonKeyCode: Int(key.rawValue), carbonModifiers: carbonModifiers)
    }
}
