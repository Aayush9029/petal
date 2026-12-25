enum CapsuleCue: Equatable, Sendable {
    case none
    case present
    case resize
    case pulse
    case dismiss

    static func transition(
        from old: FloatingCapsuleState.Phase,
        to new: FloatingCapsuleState.Phase
    ) -> Self {
        switch (old, new) {
        case (.hidden, .hidden):
            return .none
        case (_, .hidden):
            return .dismiss
        case (.hidden, _):
            return .present
        default:
            guard old != new else { return .none }
            return Stage(old) == Stage(new) ? .resize : .pulse
        }
    }

    static func transition(
        from old: FloatingCapsuleState.Phase,
        to new: FloatingCapsuleState.Phase,
        isPresented: Bool
    ) -> Self {
        transition(from: isPresented ? old : .hidden, to: new)
    }

    private enum Stage {
        case capture
        case processing
        case refining
        case status

        init(_ phase: FloatingCapsuleState.Phase) {
            switch phase {
            case .hidden, .recording, .confirmCancel:
                self = .capture
            case .trimming, .speeding, .transcribing:
                self = .processing
            case .refining:
                self = .refining
            case .copiedToClipboard, .noSpeech, .accessibilityPrompt, .accessibilityEnabled, .error:
                self = .status
            }
        }
    }
}

extension FloatingCapsuleState.Phase {
    var isProcessing: Bool {
        switch self {
        case .trimming, .speeding, .transcribing, .refining: true
        default: false
        }
    }

    var showsTranscript: Bool {
        self == .recording || self == .confirmCancel || isProcessing
    }
}
