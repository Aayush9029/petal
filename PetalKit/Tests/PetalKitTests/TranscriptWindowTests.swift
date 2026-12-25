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

    @Test func appendedWordsNeverMoveEarlierLinesAndKeepTheNewestLines() {
        var window = TranscriptWindow()
        var text = ""
        for index in 0..<60 {
            let before = window.lines
            text += (text.isEmpty ? "" : " ") + Fixture.word(index)
            window.update(" " + text + " ", cutting: Fixture.fixedWidth)

            for old in before.dropLast() {
                if let kept = window.lines.first(where: { $0.id == old.id }) {
                    #expect(Self.shown(kept) == Self.shown(old))
                }
            }
            let newest = index / Fixture.wordsPerLine
            #expect(window.lines.map(\.id) == Array(max(newest - Metrics.heldLines + 1, 0)...newest))
            #expect(text.hasSuffix(Self.held(window.lines)))
            #expect(window.lines.allSatisfy { $0.width <= Metrics.maxLineWidth })
        }
        #expect(window.lines.map(Self.shown) == [
            Fixture.sentence(40..<44), Fixture.sentence(44..<48), Fixture.sentence(48..<52),
            Fixture.sentence(52..<56), Fixture.sentence(56..<60),
        ])
    }

    @Test func inWindowRevisionRewrapsFromItsOwnLineAndShorteningKeepsThreeLines() {
        var window = Fixture.window(Fixture.sentence(0..<16))
        let before = window.lines
        let revised = Fixture.sentence(0..<9) + " x " + Fixture.sentence(10..<16)
        window.update(revised, cutting: Fixture.fixedWidth)

        #expect(Array(window.lines.prefix(2)) == Array(before.prefix(2)))
        #expect(Self.shown(window.lines[2]) == Fixture.word(8) + " x " + Fixture.sentence(10..<13))
        #expect(Self.shown(window.lines[3]) == Fixture.sentence(13..<16))

        var long = Fixture.window(Fixture.sentence(0..<24))
        long.update(Fixture.sentence(0..<16), cutting: Fixture.fixedWidth)
        #expect(long.footprint == Metrics.maxFootprint)
        #expect(long.lines.map(Self.shown) == [
            Fixture.sentence(4..<8), Fixture.sentence(8..<12), Fixture.sentence(12..<16),
        ])
        #expect(long.lines.map(\.id) == [1, 2, 3])
    }

    @Test func revisionAboveTheWindowReanchorsAndOnlyReassigningIDsChangesTheEpoch() throws {
        var window = Fixture.window(Fixture.sentence(0..<400))
        let epoch = window.epoch
        window.update(Fixture.sentence(0..<404), cutting: Fixture.fixedWidth)
        window.update(Fixture.sentence(0..<400), cutting: Fixture.fixedWidth)
        #expect(window.epoch == epoch)

        let revised = "first-word-revised " + Fixture.sentence(1..<400)
        window.update(revised, cutting: Fixture.fixedWidth)
        #expect(window.epoch == epoch + 1)
        #expect(window.lines.count == Metrics.heldLines)
        #expect(window.footprint == Metrics.maxFootprint)
        let held = Self.held(window.lines)
        #expect(revised.hasSuffix(held))
        #expect(revised.dropLast(held.count).last == " ")
        #expect(try #require(window.lines.last).fresh.hasSuffix(Fixture.word(399)))

        window.update(" ", cutting: Fixture.fixedWidth)
        #expect(window.epoch == epoch + 2)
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
        #expect(try #require(asked.max()) <= 1024)

        asked = []
        var late = TranscriptWindow()
        late.update(text, cutting: recording)
        #expect(try #require(asked.max()) <= 1024)
        #expect(late.lines.count == Metrics.heldLines)
        #expect(text.hasSuffix(Self.held(late.lines)))
    }

    @Test func newestWordsAreFreshAndFootprintFollowsTheLines() {
        let wrapped = Fixture.window(Fixture.sentence(0..<5)).lines
        #expect(wrapped.map(\.settled) == [Fixture.sentence(0..<2) + " ", ""])
        #expect(wrapped.map(\.fresh) == [Fixture.sentence(2..<4), Fixture.word(4)])

        var window = TranscriptWindow()
        #expect(window.footprint == .zero)
        window.update("hello world", cutting: Fixture.fixedWidth)
        #expect(window.footprint == CGSize(width: 11 * Fixture.charWidth + 40, height: 30))
        window.update(Fixture.sentence(0..<5), cutting: Fixture.fixedWidth)
        #expect(window.footprint == CGSize(width: 290, height: 46))
        window.update(Fixture.sentence(0..<40), cutting: Fixture.fixedWidth)
        #expect(window.footprint == CGSize(width: 290, height: 62))
        for blank in ["", " ", "\n", " \t "] {
            window.update(blank, cutting: Fixture.fixedWidth)
            #expect(window.lines.isEmpty)
            #expect(window.footprint == .zero)
        }
    }

    @Test func typesetterBreaksAtWordsAndWrapsScriptsWithoutSpaces() {
        let english = "The quick brown fox jumps over the lazy dog and keeps running through the long grass until the sun 🌅 goes down"
        var window = TranscriptWindow()
        window.update(english, cutting: TranscriptWindow.typeset)
        #expect(window.lines.count > 1)
        #expect(window.lines.allSatisfy { $0.width <= Metrics.maxLineWidth })
        #expect(Self.held(window.lines) == english)

        let japanese = String(repeating: "今日はいい天気ですね。", count: 8)
        let cuts = TranscriptWindow.typeset(japanese[...])
        #expect(cuts.count > Metrics.visibleLines)
        #expect(cuts.allSatisfy { $0.width <= Metrics.maxLineWidth })
        #expect(cuts.last?.end == japanese.endIndex)
        window.update(japanese, cutting: TranscriptWindow.typeset)
        #expect(window.footprint == Metrics.maxFootprint)
        #expect(japanese.hasSuffix(window.lines.map(Self.shown).joined()))
    }
}
