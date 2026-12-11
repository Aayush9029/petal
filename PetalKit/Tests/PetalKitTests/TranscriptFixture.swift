import CoreGraphics
@testable import UI

enum TranscriptFixture {
    static let charWidth: CGFloat = 6
    static let wordLength = 9
    static let wordsPerLine = (Int(TranscriptWindow.Metrics.maxLineWidth / charWidth) + 1) / (wordLength + 1)

    static func fixedWidth(_ text: Substring) -> [TranscriptWindow.Cut] {
        let limit = Int(TranscriptWindow.Metrics.maxLineWidth / charWidth)
        var cuts: [TranscriptWindow.Cut] = []
        var start = text.startIndex
        while start < text.endIndex {
            var end = text.index(start, offsetBy: limit, limitedBy: text.endIndex) ?? text.endIndex
            if end < text.endIndex, text[end] != " ", let space = text[start..<end].lastIndex(of: " ") {
                end = text.index(after: space)
            }
            let drawn = text[start..<end].count - text[start..<end].reversed().prefix { $0 == " " }.count
            while end < text.endIndex, text[end] == " " {
                end = text.index(after: end)
            }
            cuts.append(.init(end: end, width: CGFloat(drawn) * charWidth))
            start = end
        }
        return cuts
    }

    static func word(_ index: Int) -> String {
        let digits = String(index)
        return "w" + String(repeating: "0", count: wordLength - 1 - digits.count) + digits
    }

    static func sentence(_ words: Range<Int>) -> String {
        words.map(word).joined(separator: " ")
    }

    static func window(_ text: String) -> TranscriptWindow {
        var window = TranscriptWindow()
        window.update(text, cutting: fixedWidth)
        return window
    }

    static let tallest = window(sentence(0..<12))
}
