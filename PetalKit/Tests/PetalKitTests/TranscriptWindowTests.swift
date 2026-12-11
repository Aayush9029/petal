import CoreGraphics
import Testing
@testable import UI

@Suite struct TranscriptWindowTests {
    private typealias Metrics = TranscriptWindow.Metrics
    private typealias Line = TranscriptWindow.Line

    private static let charWidth: CGFloat = 6
    private static let wordLength = 9
    private static let wordsPerLine = (Int(Metrics.maxLineWidth / charWidth) + 1) / (wordLength + 1)

    private static func fixedWidth(_ text: Substring) -> [TranscriptWindow.Cut] {
        let limit = Int(Metrics.maxLineWidth / charWidth)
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

    private static func word(_ index: Int) -> String {
        let digits = String(index)
        return "w" + String(repeating: "0", count: wordLength - 1 - digits.count) + digits
    }

    private static func sentence(_ words: Range<Int>) -> String {
        words.map(word).joined(separator: " ")
    }

    private static func window(_ text: String) -> TranscriptWindow {
        var window = TranscriptWindow()
        window.update(text, cutting: fixedWidth)
        return window
    }

    private static func shown(_ line: Line) -> String { line.settled + line.fresh }

    private static func held(_ lines: some Sequence<Line>) -> String {
        lines.map(shown).joined(separator: " ")
    }

    @Test func appendedWordsNeverMoveEarlierLines() {
        var window = TranscriptWindow()
        var text = ""
        for index in 0..<120 {
            let before = window.lines
            text += (text.isEmpty ? "" : " ") + Self.word(index)
            window.update(text, cutting: Self.fixedWidth)

            for old in before.dropLast() {
                if let kept = window.lines.first(where: { $0.id == old.id }) {
                    #expect(Self.shown(kept) == Self.shown(old))
                }
            }
            let newest = index / Self.wordsPerLine
            #expect(window.lines.map(\.id) == Array(max(newest - Metrics.visibleLines, 0)...newest))
        }
    }

    @Test func windowKeepsTheNewestLines() {
        var window = TranscriptWindow()
        for count in 1...60 {
            let text = Self.sentence(0..<count)
            window.update(text, cutting: Self.fixedWidth)

            let wrapped = (count + Self.wordsPerLine - 1) / Self.wordsPerLine
            #expect(window.lines.count == min(wrapped, Metrics.visibleLines + 1))
            #expect(text.hasSuffix(Self.held(window.lines)))
            #expect(Self.held(window.lines.suffix(Metrics.visibleLines)).hasSuffix(Self.word(count - 1)))
            #expect(window.lines.allSatisfy { $0.width <= Metrics.maxLineWidth })
        }
        #expect(window.lines.map(Self.shown) == [
            Self.sentence(44..<48), Self.sentence(48..<52), Self.sentence(52..<56), Self.sentence(56..<60),
        ])
    }

    @Test func revisedWordRewrapsFromItsOwnLine() {
        var window = Self.window(Self.sentence(0..<16))
        let before = window.lines
        #expect(before.map(\.id) == [0, 1, 2, 3])

        let revised = Self.sentence(0..<9) + " x " + Self.sentence(10..<16)
        window.update(revised, cutting: Self.fixedWidth)

        #expect(Array(window.lines.prefix(2)) == Array(before.prefix(2)))
        #expect(Self.shown(window.lines[2]) == Self.word(8) + " x " + Self.sentence(10..<13))
        #expect(Self.shown(window.lines[3]) == Self.sentence(13..<16))
    }

    @Test func revisionAboveTheWindowReanchors() throws {
        var window = Self.window(Self.sentence(0..<400))
        let before = window.lines

        let revised = "first-word-revised " + Self.sentence(1..<400)
        window.update(revised, cutting: Self.fixedWidth)

        #expect(window.lines.count == Metrics.visibleLines + 1)
        #expect(window.footprint == Metrics.maxFootprint)
        let held = Self.held(window.lines)
        #expect(revised.hasSuffix(held))
        #expect(revised.dropLast(held.count).last == " ")
        #expect(try #require(window.lines.last).fresh.hasSuffix(Self.word(399)))
        for line in window.lines {
            let old = before.first { $0.id == line.id }
            #expect(old == nil || old == line)
        }
    }

    @Test func revisionThatShortensTheTextKeepsThreeLines() {
        var window = Self.window(Self.sentence(0..<24))
        #expect(window.lines.map(\.id) == [2, 3, 4, 5])
        #expect(window.footprint == Metrics.maxFootprint)

        let shorter = Self.sentence(0..<16)
        window.update(shorter, cutting: Self.fixedWidth)

        #expect(window.footprint == Metrics.maxFootprint)
        #expect(window.lines.map(Self.shown) == [
            Self.sentence(0..<4), Self.sentence(4..<8), Self.sentence(8..<12), Self.sentence(12..<16),
        ])
        #expect(window.lines.map(\.id) == [0, 1, 2, 3])
    }

    @Test func cuttingCostDoesNotGrowWithTheSession() throws {
        var asked: [Int] = []
        let recording: TranscriptWindow.Cutter = { text in
            asked.append(text.utf8.count)
            return Self.fixedWidth(text)
        }

        var window = TranscriptWindow()
        var text = ""
        for index in 0..<5000 {
            text += (text.isEmpty ? "" : " ") + Self.word(index)
            window.update(text, cutting: recording)
        }
        #expect(text.utf8.count > 49_000)
        #expect(asked.count >= 5000)
        #expect(try #require(asked.max()) <= 1024)

        asked = []
        var late = TranscriptWindow()
        late.update(text, cutting: recording)
        #expect(try #require(asked.max()) <= 1024)
        #expect(late.lines.count == Metrics.visibleLines + 1)
        #expect(text.hasSuffix(Self.held(late.lines)))
    }

    @Test func newestWordsAreFresh() {
        let oneLine = Self.window("alpha beta gamma delta epsilon").lines
        #expect(oneLine.map(\.settled) == ["alpha beta "])
        #expect(oneLine.map(\.fresh) == ["gamma delta epsilon"])

        let wrapped = Self.window(Self.sentence(0..<5)).lines
        #expect(wrapped.map(\.settled) == [Self.sentence(0..<2) + " ", ""])
        #expect(wrapped.map(\.fresh) == [Self.sentence(2..<4), Self.word(4)])

        #expect(Self.window("one two").lines.map(\.fresh) == ["one two"])
    }

    @Test func linesDropTheSpacesAroundThem() {
        let lines = Self.window(" " + Self.sentence(0..<5) + " ").lines
        #expect(lines.map(Self.shown) == [Self.sentence(0..<4), Self.word(4)])
    }

    @Test func textWithoutWordsNeedsNoGlass() {
        for blank in [" ", "\n", " \t "] {
            var window = Self.window(Self.sentence(0..<9))
            window.update(blank, cutting: Self.fixedWidth)
            #expect(window.lines.isEmpty)
            #expect(window.footprint == .zero)
        }
    }

    @Test func topFadeEndsAboveTheFirstLine() {
        #expect(Metrics.edgeFade < Metrics.topInset)
    }

    @Test func footprintFollowsTheLines() {
        var window = TranscriptWindow()
        #expect(window.footprint == .zero)

        window.update("hello world", cutting: Self.fixedWidth)
        #expect(window.footprint == CGSize(width: 11 * Self.charWidth + 40, height: 30))

        window.update(Self.sentence(0..<5), cutting: Self.fixedWidth)
        #expect(window.footprint == CGSize(width: 290, height: 46))

        window.update(Self.sentence(0..<9), cutting: Self.fixedWidth)
        #expect(window.footprint == CGSize(width: 290, height: 62))

        window.update(Self.sentence(0..<40), cutting: Self.fixedWidth)
        #expect(window.footprint == CGSize(width: 290, height: 62))

        window.update("", cutting: Self.fixedWidth)
        #expect(window.footprint == .zero)
        #expect(window.lines.isEmpty)
    }

    @Test func typesetterBreaksAtWords() {
        let text = "The quick brown fox jumps over the lazy dog and keeps running through the long grass until the sun 🌅 goes down"
        var window = TranscriptWindow()
        window.update(text, cutting: TranscriptWindow.typeset)

        #expect(window.lines.count > 1)
        #expect(window.lines.allSatisfy { $0.width <= Metrics.maxLineWidth })
        #expect(window.lines.dropLast().allSatisfy { $0.width > Metrics.maxLineWidth / 2 })
        #expect(Self.held(window.lines) == text)
    }

    @Test func typesetterWrapsScriptsWithoutSpaces() {
        let text = String(repeating: "今日はいい天気ですね。", count: 8)
        let cuts = TranscriptWindow.typeset(text[...])
        #expect(cuts.count > Metrics.visibleLines)
        #expect(cuts.allSatisfy { $0.width <= Metrics.maxLineWidth })
        #expect(cuts.last?.end == text.endIndex)

        var window = TranscriptWindow()
        window.update(text, cutting: TranscriptWindow.typeset)
        #expect(window.footprint == Metrics.maxFootprint)
        #expect(text.hasSuffix(window.lines.map(Self.shown).joined()))
        #expect(window.lines.last?.fresh.isEmpty == false)
    }
}
