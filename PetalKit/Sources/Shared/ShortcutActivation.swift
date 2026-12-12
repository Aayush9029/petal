import Foundation

public enum ShortcutActivation: String, CaseIterable, Identifiable, Sendable {
    case holdOrToggle
    case hold
    case toggle

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .holdOrToggle: "Hold or Toggle"
        case .hold: "Hold"
        case .toggle: "Toggle"
        }
    }

    public var summary: String {
        switch self {
        case .holdOrToggle: "Hold to dictate and release to stop. A quick tap keeps recording until you press again."
        case .hold: "Hold to dictate. Release to stop."
        case .toggle: "Press to start recording. Press again to stop."
        }
    }

    public func keepsRecordingRunning(afterHolding hold: TimeInterval, holdDuration: PushToTalkThreshold) -> Bool {
        switch self {
        case .holdOrToggle: hold < holdDuration.seconds
        case .hold: false
        case .toggle: true
        }
    }
}
