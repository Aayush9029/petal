import Shared
import SwiftUI

extension SettingsTab {
    var title: String {
        switch self {
        case .general: "General"
        case .transcription: "Models"
        case .dictionary: "Dictionary"
        case .intelligence: "Intelligence"
        case .router: "Router"
        case .recording: "Recording"
        case .history: "History"
        case .advanced: "Advanced"
        }
    }

    var symbol: String {
        switch self {
        case .general: "gearshape"
        case .transcription: "cube"
        case .dictionary: "character.book.closed"
        case .intelligence: "sparkles"
        case .router: "arrow.triangle.branch"
        case .recording: "mic"
        case .history: "clock"
        case .advanced: "slider.horizontal.3"
        }
    }

    var fill: Color {
        switch self {
        case .general: .indigo
        case .transcription: .purple
        case .dictionary: .green
        case .intelligence: .blue
        case .router: .teal
        case .recording: .pink
        case .history: .orange
        case .advanced: .gray
        }
    }
}

extension SettingsTab {
    /// A sidebar `List` selects an optional tab. Clearing the selection keeps the current tab.
    var listSelection: SettingsTab? {
        get { self }
        set { if let newValue { self = newValue } }
    }
}
