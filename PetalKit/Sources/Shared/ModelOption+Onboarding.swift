public extension ModelOption {
    /// The short list for a first run. No model here is larger than 1.2 GB.
    static var suggested: [Self] {
        let available = allCases
        let picks: [Self] = [
            .cohereTranscribe2Nano, .whisperLargeV3Turbo, .parakeetTDT06BV3, .nemotronUnified06B, .parakeetTDTCTC110M, .appleSpeech,
        ]
        return picks.filter(available.contains)
    }

    /// The number of languages the model transcribes. Apple Speech follows the languages of macOS, so it has no fixed number.
    var languageCount: Int? {
        switch self {
        case .appleSpeech: nil
        case .orukFourier2B8bit, .parakeetUnified06B, .parakeetTDTCTC110M: 1
        case .mini3b8bit: 13
        case .cohereTranscribe2Nano, .cohereTranscribe: 14
        case .nemotronUnified06B, .parakeetTDT06BV3: 25
        case .qwen3ASR17B8bit: 30
        case .whisperLargeV3Turbo: 99
        }
    }
}
