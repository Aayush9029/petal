import CoreGraphics
import Foundation

struct TranscriptWindow: Equatable, Sendable {
    enum Metrics {
        static let visibleLines = 3
        static let scrollLag = 2
        static let heldLines = visibleLines + scrollLag
        static let lineHeight: CGFloat = 16
        static let maxLineWidth: CGFloat = 250
        static let sideInset: CGFloat = 20
        static let topInset: CGFloat = 13
        static let bottomInset: CGFloat = 1
        static let edgeFade: CGFloat = 10
        // Glyph ink may pass its typographic box, and the drawn width may differ from the typeset width, by this much.
        static let overhang: CGFloat = 1
        static let revealFeather: CGFloat = 8
        static let maxFootprint = CGSize(
            width: maxLineWidth + 2 * sideInset,
            height: CGFloat(visibleLines) * lineHeight + topInset + bottomInset
        )
    }

    struct Line: Equatable, Sendable, Identifiable {
        let id: Int
        var settled: String
        var fresh: String
        var width: CGFloat
    }

    struct Cut: Sendable {
        var end: String.Index
        var width: CGFloat
    }

    typealias Cutter = (Substring) -> [Cut]

    private(set) var lines: [Line] = []
    // Line ids are comparable only between windows of one epoch.
    private(set) var epoch = 0

    private var anchor = 0
    private var firstID = 0
    private var bytesBeforeAnchor: [UInt8] = []

    private static let reach = 1024
    private static let checkedByteCount = 16
    private static let freshWords = 3

    var footprint: CGSize {
        let shown = min(lines.count, Metrics.visibleLines)
        guard shown > 0 else { return .zero }
        return CGSize(
            width: blockWidth + 2 * Metrics.sideInset,
            height: CGFloat(shown) * Metrics.lineHeight + Metrics.topInset + Metrics.bottomInset
        )
    }

    var blockWidth: CGFloat {
        guard let newest = lines.last else { return 0 }
        return hasWrapped ? Metrics.maxLineWidth : newest.width
    }

    private var hasWrapped: Bool {
        lines.last.map { $0.id > 0 } ?? false
    }

    func shows(_ line: Line) -> Bool {
        guard let newest = lines.last else { return false }
        return newest.id - line.id < Metrics.visibleLines
    }

    static func hasWords(_ text: String) -> Bool {
        text.contains { !$0.isWhitespace }
    }

    mutating func update(_ text: String, cutting cut: Cutter) {
        guard Self.hasWords(text) else {
            let epoch = epoch + 1
            self = TranscriptWindow()
            self.epoch = epoch
            return
        }
        var text = text
        text.makeContiguousUTF8()

        let lostAnchor = !isAnchored(in: text.utf8)
        if lostAnchor {
            reanchor(in: text)
        }
        var tail = Self.tail(of: text, from: anchor)
        var cuts = cut(tail)
        let shrankBelowTheWindow = !lostAnchor && anchor > 0 && cuts.count < Metrics.visibleLines
        if shrankBelowTheWindow {
            reanchor(in: text)
            tail = Self.tail(of: text, from: anchor)
            cuts = cut(tail)
        }

        let scrolledOut = max(cuts.count - Metrics.heldLines, 0)
        var lineStart = scrolledOut > 0 ? cuts[scrolledOut - 1].end : tail.startIndex
        anchor += tail.utf8.distance(from: tail.startIndex, to: lineStart)
        firstID += scrolledOut
        bytesBeforeAnchor = Array(
            text.utf8[text.utf8.index(lineStart, offsetBy: -min(Self.checkedByteCount, anchor))..<lineStart]
        )

        let freshStart = Self.freshStart(in: text[lineStart...])
        lines = cuts[scrolledOut...].enumerated().map { offset, piece in
            defer { lineStart = piece.end }
            let words = Self.trimmed(text[lineStart..<piece.end])
            let split = min(max(freshStart, words.startIndex), words.endIndex)
            return Line(
                id: firstID + offset,
                settled: String(words[..<split]),
                fresh: String(words[split...]),
                width: piece.width
            )
        }
    }

    private func isAnchored(in utf8: String.UTF8View) -> Bool {
        let behind = utf8.count - anchor
        guard behind >= 0, behind <= Self.reach else { return false }
        let end = utf8.index(utf8.startIndex, offsetBy: anchor)
        let start = utf8.index(end, offsetBy: -bytesBeforeAnchor.count)
        return utf8[start..<end].elementsEqual(bytesBeforeAnchor)
    }

    private mutating func reanchor(in text: String) {
        let utf8 = text.utf8
        let rough = Self.tail(of: text, from: max(utf8.count - Self.reach / 2, 0))
        var start = rough.startIndex
        if start > text.startIndex,
           let space = rough.firstIndex(where: \.isWhitespace),
           let word = rough[space...].firstIndex(where: { !$0.isWhitespace }) {
            start = word
        }
        anchor = utf8.distance(from: utf8.startIndex, to: start)
        firstID = anchor == 0 ? 0 : (lines.last?.id ?? 0) + 1
        epoch += 1
    }

    private static func tail(of text: String, from offset: Int) -> Substring {
        text[text.utf8.index(text.startIndex, offsetBy: offset)...]
    }

    private static func freshStart(in held: Substring) -> String.Index {
        var start = held.startIndex
        var words = 0
        held.enumerateSubstrings(
            in: held.startIndex...,
            options: [.byWords, .reverse, .substringNotRequired]
        ) { _, range, _, stop in
            start = range.lowerBound
            words += 1
            stop = words == freshWords
        }
        return start
    }

    private static func trimmed(_ line: Substring) -> Substring {
        guard let first = line.firstIndex(where: { !$0.isWhitespace }),
              let last = line.lastIndex(where: { !$0.isWhitespace })
        else { return line[line.endIndex...] }
        return line[first...last]
    }
}
