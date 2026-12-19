enum OnboardingScene: Hashable {
    case history(transcript: Bool, audio: Bool)
    case cleanupOff
    case cleanupPetalW1
    case cleanupAppleIntelligence
    case cleanupCloud
    case microphone
    case accessibility
}
