import Foundation
import WhisperKit

final class PlaceholderWhisperTokenizer: WhisperTokenizer {
    let specialTokens = SpecialTokens(
        endToken: 50_257,
        englishToken: 50_259,
        noSpeechToken: 50_362,
        noTimestampsToken: 50_363,
        specialTokenBegin: 50_257,
        startOfPreviousToken: 50_361,
        startOfTranscriptToken: 50_258,
        timeTokenBegin: 50_364,
        transcribeToken: 50_359,
        translateToken: 50_358,
        whitespaceToken: 220
    )
    let allLanguageTokens: Set<Int> = []
    func encode(text: String) -> [Int] { [] }
    func decode(tokens: [Int]) -> String { "" }
    func convertTokenToId(_ token: String) -> Int? { nil }
    func convertIdToToken(_ id: Int) -> String? { nil }
    func splitToWordTokens(tokenIds: [Int]) -> (words: [String], wordTokens: [[Int]]) { ([], []) }
}

final class LocalWhisperTokenizer: WhisperTokenizer {
    private let tokenizer: TokenizerWrapper
    let specialTokens: SpecialTokens
    let allLanguageTokens: Set<Int>

    init(tokenizer: TokenizerWrapper) {
        self.tokenizer = tokenizer
        let specialTokens = SpecialTokens(
            endToken: tokenizer.convertTokenToId("<|endoftext|>") ?? 50_257,
            englishToken: tokenizer.convertTokenToId("<|en|>") ?? 50_259,
            noSpeechToken: tokenizer.convertTokenToId("<|nospeech|>") ?? 50_362,
            noTimestampsToken: tokenizer.convertTokenToId("<|notimestamps|>") ?? 50_363,
            specialTokenBegin: tokenizer.convertTokenToId("<|endoftext|>") ?? 50_257,
            startOfPreviousToken: tokenizer.convertTokenToId("<|startofprev|>") ?? 50_361,
            startOfTranscriptToken: tokenizer.convertTokenToId("<|startoftranscript|>") ?? 50_258,
            timeTokenBegin: tokenizer.convertTokenToId("<|0.00|>") ?? 50_364,
            transcribeToken: tokenizer.convertTokenToId("<|transcribe|>") ?? 50_359,
            translateToken: tokenizer.convertTokenToId("<|translate|>") ?? 50_358,
            whitespaceToken: tokenizer.convertTokenToId(" ") ?? 220
        )
        self.specialTokens = specialTokens
        self.allLanguageTokens = Set(
            Constants.languages
                .compactMap { tokenizer.convertTokenToId("<|\($0.value)|>") }
                .filter { $0 > specialTokens.specialTokenBegin }
        )
    }

    func encode(text: String) -> [Int] { tokenizer.encode(text: text) }
    func decode(tokens: [Int]) -> String { tokenizer.decode(tokens: tokens) }
    func convertTokenToId(_ token: String) -> Int? { tokenizer.convertTokenToId(token) }
    func convertIdToToken(_ id: Int) -> String? { tokenizer.convertIdToToken(id) }

    func splitToWordTokens(tokenIds: [Int]) -> (words: [String], wordTokens: [[Int]]) {
        let replacement = "\u{fffd}"
        let decodedFull = tokenizer.decode(tokens: tokenIds)
        var subwords: [String] = []
        var subwordTokensList: [[Int]] = []
        var currentTokens: [Int] = []
        for token in tokenIds {
            currentTokens.append(token)
            let decoded = tokenizer.decode(tokens: currentTokens)
            let hasReplacementInFull = decoded.range(of: replacement).map { decodedFull[$0] == replacement } ?? false
            if !decoded.contains(replacement) || hasReplacementInFull {
                subwords.append(decoded)
                subwordTokensList.append(currentTokens)
                currentTokens = []
            }
        }
        var words: [String] = []
        var wordTokens: [[Int]] = []
        for (subword, subwordTokens) in zip(subwords, subwordTokensList) {
            let special = (subwordTokens.first ?? 0) >= specialTokens.specialTokenBegin
            let withSpace = subword.hasPrefix(" ")
            var punctuation = false
            if let scalar = UnicodeScalar(subword.trimmingCharacters(in: .whitespaces)) {
                punctuation = CharacterSet.punctuationCharacters.contains(scalar)
            }
            if special || withSpace || punctuation || words.isEmpty {
                words.append(subword)
                wordTokens.append(subwordTokens)
            } else {
                words[words.count - 1] += subword
                wordTokens[wordTokens.count - 1].append(contentsOf: subwordTokens)
            }
        }
        return (words, wordTokens)
    }
}
