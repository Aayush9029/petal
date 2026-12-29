import Foundation
import TinyASR

public enum SpokenLanguage: String, CaseIterable, Identifiable, Sendable {
    case arabic = "ar"
    case cantonese = "yue"
    case chinese = "zh"
    case czech = "cs"
    case danish = "da"
    case dutch = "nl"
    case english = "en"
    case filipino = "tl"
    case finnish = "fi"
    case french = "fr"
    case german = "de"
    case greek = "el"
    case hindi = "hi"
    case hungarian = "hu"
    case indonesian = "id"
    case italian = "it"
    case japanese = "ja"
    case korean = "ko"
    case macedonian = "mk"
    case malay = "ms"
    case persian = "fa"
    case polish = "pl"
    case portuguese = "pt"
    case romanian = "ro"
    case russian = "ru"
    case spanish = "es"
    case swedish = "sv"
    case thai = "th"
    case turkish = "tr"
    case ukrainian = "uk"
    case vietnamese = "vi"

    public var id: String { rawValue }

    /// The ISO code, which Whisper expects.
    public var code: String { rawValue }

    /// The English name, which Qwen3 ASR expects.
    public var name: String {
        switch self {
        case .arabic: "Arabic"
        case .cantonese: "Cantonese"
        case .chinese: "Chinese"
        case .czech: "Czech"
        case .danish: "Danish"
        case .dutch: "Dutch"
        case .english: "English"
        case .filipino: "Filipino"
        case .finnish: "Finnish"
        case .french: "French"
        case .german: "German"
        case .greek: "Greek"
        case .hindi: "Hindi"
        case .hungarian: "Hungarian"
        case .indonesian: "Indonesian"
        case .italian: "Italian"
        case .japanese: "Japanese"
        case .korean: "Korean"
        case .macedonian: "Macedonian"
        case .malay: "Malay"
        case .persian: "Persian"
        case .polish: "Polish"
        case .portuguese: "Portuguese"
        case .romanian: "Romanian"
        case .russian: "Russian"
        case .spanish: "Spanish"
        case .swedish: "Swedish"
        case .thai: "Thai"
        case .turkish: "Turkish"
        case .ukrainian: "Ukrainian"
        case .vietnamese: "Vietnamese"
        }
    }
}

extension SpokenLanguage {
    public static func tinyASRLanguage(
        chosen: Self?,
        pack: TinyASRPack = .recommended,
        preferredLanguages: [String] = Locale.preferredLanguages
    ) -> Self {
        preferred(chosen, languages: preferredLanguages, supported: Set(pack.languages.compactMap(Self.init(rawValue:))))
    }

    /// Languages that both Cohere Transcribe backends accept.
    public static let cohereLanguages: Set<Self> = [
        .arabic, .chinese, .dutch, .english, .french, .german, .greek, .italian,
        .japanese, .korean, .polish, .portuguese, .spanish, .vietnamese,
    ]

    /// Cohere Transcribe cannot detect the language and falls back to English, which translates other speech.
    /// On Automatic, use the first Mac language that Cohere knows.
    public static func cohereLanguage(
        chosen: Self?,
        preferredLanguages: [String] = Locale.preferredLanguages
    ) -> Self {
        preferred(chosen, languages: preferredLanguages, supported: cohereLanguages)
    }

    fileprivate static func preferred(_ chosen: Self?, languages: [String], supported: Set<Self>) -> Self {
        if let chosen, supported.contains(chosen) { return chosen }
        for identifier in languages {
            guard let code = Locale(identifier: identifier).language.languageCode?.identifier,
                  let language = Self(rawValue: code),
                  supported.contains(language)
            else { continue }
            return language
        }
        return .english
    }
}

extension ModelOption {
    package func preferredSpokenLanguage(_ languages: [String] = Locale.preferredLanguages) -> SpokenLanguage {
        SpokenLanguage.preferred(nil, languages: languages, supported: Set(spokenLanguages))
    }

    public var spokenLanguages: [SpokenLanguage] {
        switch self {
        case .telegramTinyASR: TinyASRPack.recommended.languages.compactMap(SpokenLanguage.init(rawValue:))
        case .telegramTinyASRLatin: TinyASRPack.enEsItPt.languages.compactMap(SpokenLanguage.init(rawValue:))
        case .cohereTranscribe, .cohereTranscribe2Nano: SpokenLanguage.allCases.filter(SpokenLanguage.cohereLanguages.contains)
        case .qwen3ASR17B8bit: SpokenLanguage.allCases.filter { $0 != .ukrainian }
        case .whisperLargeV3Turbo: SpokenLanguage.allCases
        default: []
        }
    }
}
