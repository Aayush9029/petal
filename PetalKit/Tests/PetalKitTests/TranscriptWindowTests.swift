import CoreGraphics
import Testing
@testable import UI

@Suite struct TranscriptWindowTests {
    private typealias Metrics = TranscriptWindow.Metrics
    private typealias Line = TranscriptWindow.Line
    private typealias Fixture = TranscriptFixture

    private static func shown(_ line: Line) -> String { line.settled + line.fresh }

    private static func held(_ lines: some Sequence<Line>) -> String {
        lines.map(shown).joined(separator: " ")
    }

    @Test func appendedWordsNeverMoveEarlierLines() {
        var window = TranscriptWindow()
        var text = ""
        for index in 0..<120 {
            let before = window.lines
            text += (text.isEmpty ? "" : " ") + Fixture.word(index)
            window.update(text, cutting: Fixture.fixedWidth)

            for old in before.dropLast() {
                if let kept = window.lines.first(where: { $0.id == old.id }) {
                    #expect(Self.shown(kept) == Self.shown(old))
                }
            }
            let newest = index / Fixture.wordsPerLine
            #expect(window.lines.map(\.id) == Array(max(newest - Metrics.heldLines + 1, 0)...newest))
        }
    }

    @Test func windowKeepsTheNewestLines() {
        var window = TranscriptWindow()
        for count in 1...60 {
            let text = Fixture.sentence(0..<count)
            window.update(text, cutting: Fixture.fixedWidth)

            let wrapped = (count + Fixture.wordsPerLine - 1) / Fixture.wordsPerLine
            #expect(window.lines.count == min(wrapped, Metrics.heldLines))
            #expect(text.hasSuffix(Self.held(window.lines)))
            #expect(Self.held(window.lines.suffix(Metrics.visibleLines)).hasSuffix(Fixture.word(count - 1)))
            #expect(window.lines.allSatisfy { $0.width <= Metrics.maxLineWidth })
        }
        #expect(window.lines.map(Self.shown) == [
            Fixture.sentence(40..<44), Fixture.sentence(44..<48), Fixture.sentence(48..<52),
            Fixture.sentence(52..<56), Fixture.sentence(56..<60),
        ])
    }

    @Test func revisedWordRewrapsFromItsOwnLine() {
        var window = Fixture.window(Fixture.sentence(0..<16))
        let before = window.lines
        #expect(before.map(\.id) == [0, 1, 2, 3])

        let revised = Fixture.sentence(0..<9) + " x " + Fixture.sentence(10..<16)
        window.update(revised, cutting: Fixture.fixedWidth)

        #expect(Array(window.lines.prefix(2)) == Array(before.prefix(2)))
        #expect(Self.shown(window.lines[2]) == Fixture.word(8) + " x " + Fixture.sentence(10..<13))
        #expect(Self.shown(window.lines[3]) == Fixture.sentence(13..<16))
    }

    @Test func revisionAboveTheWindowReanchors() throws {
        var window = Fixture.window(Fixture.sentence(0..<400))
        let before = window.lines
        let epoch = window.epoch

        let revised = "first-word-revised " + Fixture.sentence(1..<400)
        window.update(revised, cutting: Fixture.fixedWidth)

        #expect(window.epoch != epoch)
        #expect(window.lines.count == Metrics.heldLines)
        #expect(window.footprint == Metrics.maxFootprint)
        let held = Self.held(window.lines)
        #expect(revised.hasSuffix(held))
        #expect(revised.dropLast(held.count).last == " ")
        #expect(try #require(window.lines.last).fresh.hasSuffix(Fixture.word(399)))
        for line in window.lines {
            let old = before.first { $0.id == line.id }
            #expect(old == nil || old == line)
        }
    }

    @Test func revisionThatShortensTheTextKeepsThreeLines() {
        var window = Fixture.window(Fixture.sentence(0..<24))
        #expect(window.lines.map(\.id) == [1, 2, 3, 4, 5])
        #expect(window.footprint == Metrics.maxFootprint)

        let shorter = Fixture.sentence(0..<16)
        window.update(shorter, cutting: Fixture.fixedWidth)

        #expect(window.footprint == Metrics.maxFootprint)
        #expect(window.lines.map(Self.shown) == [
            Fixture.sentence(4..<8), Fixture.sentence(8..<12), Fixture.sentence(12..<16),
        ])
        #expect(window.lines.map(\.id) == [1, 2, 3])
    }

    @Test func cuttingCostDoesNotGrowWithTheSession() throws {
        var asked: [Int] = []
        let recording: TranscriptWindow.Cutter = { text in
            asked.append(text.utf8.count)
            return Fixture.fixedWidth(text)
        }

        var window = TranscriptWindow()
        var text = ""
        for index in 0..<5000 {
            text += (text.isEmpty ? "" : " ") + Fixture.word(index)
            window.update(text, cutting: recording)
        }
        #expect(text.utf8.count > 49_000)
        #expect(asked.count >= 5000)
        #expect(try #require(asked.max()) <= 1024)

        asked = []
        var late = TranscriptWindow()
        late.update(text, cutting: recording)
        #expect(try #require(asked.max()) <= 1024)
        #expect(late.lines.count == Metrics.heldLines)
        #expect(text.hasSuffix(Self.held(late.lines)))
    }

    @Test func newestWordsAreFresh() {
        let oneLine = Fixture.window("alpha beta gamma delta epsilon").lines
        #expect(oneLine.map(\.settled) == ["alpha beta "])
        #expect(oneLine.map(\.fresh) == ["gamma delta epsilon"])

        let wrapped = Fixture.window(Fixture.sentence(0..<5)).lines
        #expect(wrapped.map(\.settled) == [Fixture.sentence(0..<2) + " ", ""])
        #expect(wrapped.map(\.fresh) == [Fixture.sentence(2..<4), Fixture.word(4)])

        #expect(Fixture.window("one two").lines.map(\.fresh) == ["one two"])
    }

    @Test func linesDropTheSpacesAroundThem() {
        let lines = Fixture.window(" " + Fixture.sentence(0..<5) + " ").lines
        #expect(lines.map(Self.shown) == [Fixture.sentence(0..<4), Fixture.word(4)])
    }

    @Test func onlyReassigningIDsChangesTheEpoch() {
        var window = Fixture.window(Fixture.sentence(0..<24))
        let epoch = window.epoch
        window.update(Fixture.sentence(0..<30), cutting: Fixture.fixedWidth)
        window.update(Fixture.sentence(0..<27) + " x " + Fixture.sentence(28..<30), cutting: Fixture.fixedWidth)
        window.update(Fixture.sentence(0..<24), cutting: Fixture.fixedWidth)
        #expect(window.epoch == epoch)

        window.update("revised " + Fixture.sentence(1..<16), cutting: Fixture.fixedWidth)
        #expect(window.epoch == epoch + 1)
        window.update(" ", cutting: Fixture.fixedWidth)
        #expect(window.epoch == epoch + 2)
        window.update(" ", cutting: Fixture.fixedWidth)
        #expect(window.epoch == epoch + 3)
    }

    @Test func textWithoutWordsNeedsNoGlass() {
        for blank in [" ", "\n", " \t "] {
            var window = Fixture.window(Fixture.sentence(0..<9))
            window.update(blank, cutting: Fixture.fixedWidth)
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

        window.update("hello world", cutting: Fixture.fixedWidth)
        #expect(window.footprint == CGSize(width: 11 * Fixture.charWidth + 40, height: 30))

        window.update(Fixture.sentence(0..<5), cutting: Fixture.fixedWidth)
        #expect(window.footprint == CGSize(width: 290, height: 46))

        window.update(Fixture.sentence(0..<9), cutting: Fixture.fixedWidth)
        #expect(window.footprint == CGSize(width: 290, height: 62))

        window.update(Fixture.sentence(0..<40), cutting: Fixture.fixedWidth)
        #expect(window.footprint == CGSize(width: 290, height: 62))

        window.update("", cutting: Fixture.fixedWidth)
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
