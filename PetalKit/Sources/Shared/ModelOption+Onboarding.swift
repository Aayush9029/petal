public extension ModelOption {
    /// The short list for a first run. No model here is larger than 1.2 GB.
    static var suggested: [Self] {
        let picks: [Self] = [
            .cohereTranscribe2Nano, .whisperLargeV3Turbo, .telegramTinyASR, .telegramTinyASRLatin,
            .parakeetTDT06BV3, .nemotronUnified06B, .parakeetTDTCTC110M, .appleSpeech,
        ]
        return picks.filter(\.isSupportedOnCurrentDevice)
    }
}
