import CoreGraphics
import Foundation

/// The last lines of a transcript that grows at its end.
///
/// Lines are cut greedily from a fixed anchor, so appended words can change only the last line,
/// and each update cuts a few lines of text however long the session is.
struct TranscriptWindow: Equatable, Sendable {
    enum Metrics {
        static let visibleLines = 3
        static let lineHeight: CGFloat = 16
        static let maxLineWidth: CGFloat = 250
        static let sideInset: CGFloat = 20
        static let topInset: CGFloat = 13
        static let bottomInset: CGFloat = 1
        /// Shorter than `topInset`, so the glass edge never dims resting words.
        static let edgeFade: CGFloat = 10
        static let maxFootprint = CGSize(
            width: maxLineWidth + 2 * sideInset,
            height: CGFloat(visibleLines) * lineHeight + topInset + bottomInset
        )
    }

    struct Line: Equatable, Sendable, Identifiable {
        /// Position in the session's wrap. A line keeps its id for as long as it is on screen.
        let id: Int
        var settled: String
        var fresh: String
        var width: CGFloat
    }

    struct Cut: Sendable {
        var end: String.Index
        var width: CGFloat
    }

    /// Cuts text into lines no wider than `Metrics.maxLineWidth`, greedily from its start.
    typealias Cutter = (Substring) -> [Cut]

    /// Newest last. Holds one line more than is visible, so a line that scrolls out has somewhere to go.
    private(set) var lines: [Line] = []

    private var anchor = 0
    private var firstID = 0
    /// The bytes just before the anchor. If they change, the recogniser revised text above the window.
    private var seam: [UInt8] = []

    private static let reach = 1024
    private static let seamLength = 16
    private static let freshWords = 3

    /// The glass these lines need above the row, in the form `CapsuleTimeline.setLoft` takes.
    var footprint: CGSize {
        let shown = min(lines.count, Metrics.visibleLines)
        guard shown > 0 else { return .zero }
        return CGSize(
            width: blockWidth + 2 * Metrics.sideInset,
            height: CGFloat(shown) * Metrics.lineHeight + Metrics.topInset + Metrics.bottomInset
        )
    }

    /// A single unwrapped line hugs its words. Wrapped text keeps the full width, so the capsule
    /// does not change width each time a line scrolls out.
    var blockWidth: CGFloat {
        guard let newest = lines.last else { return 0 }
        return newest.id > 0 ? Metrics.maxLineWidth : newest.width
    }

    mutating func update(_ text: String, cutting cut: Cutter) {
        guard !text.isEmpty else {
            self = TranscriptWindow()
            return
        }
        // Byte offsets are constant time only in native UTF-8 storage.
        var text = text
        text.makeContiguousUTF8()

        let isRevised = !isAnchored(in: text.utf8)
        if isRevised {
            reanchor(in: text)
        }
        var tail = Self.tail(of: text, from: anchor)
        var cuts = cut(tail)
        // A revision that shortened the text must not shrink the capsule.
        if !isRevised, anchor > 0, cuts.count < Metrics.visibleLines {
            reanchor(in: text)
            tail = Self.tail(of: text, from: anchor)
            cuts = cut(tail)
        }

        let scrolledOut = max(cuts.count - Metrics.visibleLines - 1, 0)
        var lineStart = scrolledOut > 0 ? cuts[scrolledOut - 1].end : tail.startIndex
        anchor += tail.utf8.distance(from: tail.startIndex, to: lineStart)
        firstID += scrolledOut
        seam = Array(text.utf8[text.utf8.index(lineStart, offsetBy: -min(Self.seamLength, anchor))..<lineStart])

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
        return utf8[utf8.index(end, offsetBy: -seam.count)..<end].elementsEqual(seam)
    }

    /// Moves the anchor to a word start near the end. The lines get ids no line on screen has,
    /// except at the start of the text, where the wrap is the session's own.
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
    }

    private static func tail(of text: String, from offset: Int) -> Substring {
        text[text.utf8.index(text.startIndex, offsetBy: offset)...]
    }

    /// The start of the newest few words. Word boundaries come from ICU, so scripts without spaces work.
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
