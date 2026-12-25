import Shared
import Testing

struct CohereLanguageTests {
    @Test func chosenLanguageWinsAndAutomaticFallsBackToFirstSupportedMacLanguage() {
        #expect(SpokenLanguage.cohereLanguage(chosen: nil, preferredLanguages: ["de-DE", "en-US"]) == .german)
        #expect(SpokenLanguage.cohereLanguage(chosen: nil, preferredLanguages: ["ru-RU", "fr-CA"]) == .french)
        #expect(SpokenLanguage.cohereLanguage(chosen: nil, preferredLanguages: ["ru-RU"]) == .english)
        #expect(SpokenLanguage.cohereLanguage(chosen: .german, preferredLanguages: ["en-US"]) == .german)
        #expect(SpokenLanguage.cohereLanguage(chosen: .russian, preferredLanguages: ["de-DE"]) == .german)
    }
}
