import Foundation
import IdentifiedCollections
import Sharing
import Tagged

/// A word that Petal must spell correctly, for example a name or a product.
public struct DictionaryEntry: Codable, Equatable, Hashable, Identifiable, Sendable {
    public typealias ID = Tagged<Self, UUID>

    public var id: ID
    public var word: String
    /// Comma-separated spellings that the speech model writes in place of `word`.
    public var soundsLike: String

    public init(id: ID, word: String = "", soundsLike: String = "") {
        self.id = id
        self.word = word
        self.soundsLike = soundsLike
    }

    public var trimmedWord: String {
        word.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public var aliases: [String] {
        soundsLike
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && $0.caseInsensitiveCompare(trimmedWord) != .orderedSame }
    }

    public var isValid: Bool {
        !trimmedWord.isEmpty
    }

    public func matches(_ query: String) -> Bool {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return query.isEmpty || word.localizedCaseInsensitiveContains(query) || soundsLike.localizedCaseInsensitiveContains(query)
    }

    static let petal = DictionaryEntry(
        id: ID(UUID(uuidString: "D1C70000-0000-4000-8000-000000000001")!),
        word: "Petal",
        soundsLike: "pedal"
    )
}

public enum TranscriptDictionary {
    /// Writes each word with the user's spelling: it replaces the aliases and fixes the case of the word.
    /// Only whole words and phrases match, with no attention to case. A longer phrase goes first.
    public static func apply(_ entries: some Sequence<DictionaryEntry>, to text: String) -> String {
        let rules = entries
            .filter(\.isValid)
            .flatMap { entry in ([entry.trimmedWord] + entry.aliases).map { (spoken: $0, written: entry.trimmedWord) } }
            .sorted { $0.spoken.count > $1.spoken.count }
        guard !rules.isEmpty, !text.isEmpty else { return text }

        var result = text
        for rule in rules {
            let words = rule.spoken
                .split(whereSeparator: \.isWhitespace)
                .map { NSRegularExpression.escapedPattern(for: String($0)) }
            let pattern = "(?<![\\p{L}\\p{N}])" + words.joined(separator: "\\s+") + "(?![\\p{L}\\p{N}])"
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { continue }
            result = regex.stringByReplacingMatches(
                in: result,
                range: NSRange(result.startIndex..., in: result),
                withTemplate: NSRegularExpression.escapedTemplate(for: rule.written)
            )
        }
        return result
    }
}

public extension SharedKey where Self == FileStorageKey<IdentifiedArrayOf<DictionaryEntry>>.Default {
    static var transcriptDictionary: Self {
        Self[
            .fileStorage(PetalPaths.documents.appending(component: "dictionary.json")),
            default: [.petal]
        ]
    }
}
