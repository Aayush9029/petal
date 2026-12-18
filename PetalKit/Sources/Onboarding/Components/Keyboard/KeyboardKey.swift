import Shared

struct KeyboardKey: Identifiable {
    enum Role: Hashable {
        case key(UInt16)
        case modifier(SidedModifier, ModifierSide)
        case function
        case inert
    }

    let label: String
    var units: Double = 1
    let role: Role

    var id: String { "\(label)-\(role)" }

    func isPart(of chord: KeyChord) -> Bool {
        switch role {
        case let .key(code):
            chord.key?.rawValue == code
        case let .modifier(group, side):
            switch required(group, in: chord.modifiers) {
            case nil: false
            case .either?: side == .left
            case let required?: required == side
            }
        case .function:
            chord.modifiers.function
        case .inert:
            false
        }
    }

    private func required(_ group: SidedModifier, in modifiers: ModifierSet) -> ModifierSide? {
        switch group {
        case .control: modifiers.control.map { _ in .left }
        case .option: modifiers.option
        case .shift: modifiers.shift
        case .command: modifiers.command
        }
    }
}
