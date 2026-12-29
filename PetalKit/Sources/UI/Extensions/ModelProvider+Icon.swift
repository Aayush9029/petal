import Assets
import Shared
import SwiftUI

public extension ModelOption {
    var icon: Image {
        self == .telegramTinyASRLatin ? .telegramLatin : provider.icon
    }
}

public extension ModelProvider {
    var icon: Image {
        switch self {
        case .appleSpeech: .swiftLogo
        case .cohere: .cohere
        case .telegram: .telegram
        case .mlxAudio: .qwen
        case .nvidia: .nvidia
        case .whisperKit: .openai
        case .voxtralCore: .mistral
        }
    }
}
