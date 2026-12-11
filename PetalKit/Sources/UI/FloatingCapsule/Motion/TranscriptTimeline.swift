import CoreGraphics

struct TranscriptPose: Equatable, Sendable {
    struct Line: Equatable, Sendable, Identifiable {
        var text: TranscriptWindow.Line
        var box: CGRect
        var inked: CGRect
        var feather: CGFloat
        var opacity: Double

        var id: Int { text.id }
    }

    var size: CGSize
    var block: CGRect
    var lines: [Line]

    static let empty = TranscriptPose(size: .zero, block: .zero, lines: [])
}

struct TranscriptTimeline: Equatable, Sendable {
    private typealias Metrics = TranscriptWindow.Metrics
    private typealias Curve = CapsuleChoreography

    private struct Entry: Equatable, Sendable {
        var line: TranscriptWindow.Line
        var reveal: CapsuleSpring
    }

    // A wrapped block already has the room for a new word. A single line gets its room from the glass.
    static let writingOmega = CapsuleTimeline.sizeOmega * 3

    private var entries: [Entry] = []
    private var epoch = 0
    private var block = CapsuleSpring(0, omega: CapsuleTimeline.sizeOmega)
    private var scroll = CapsuleSpring(0, omega: CapsuleTimeline.sizeOmega)

    var lastStart: Double {
        ([block.start, scroll.start] + entries.map(\.reveal.start)).max() ?? -.infinity
    }

    mutating func show(_ window: TranscriptWindow, at time: Double, snap: Bool) {
        guard let newest = window.lines.last else { return }
        let snap = snap || entries.isEmpty || window.epoch != epoch
        epoch = window.epoch
        let pace = window.hasWrapped ? Self.writingOmega : CapsuleTimeline.sizeOmega
        let old = entries
        entries = window.lines.map { line in
            let kept = snap ? nil : old.first { $0.line.id == line.id }?.reveal
            var reveal = kept ?? CapsuleSpring(line.width, omega: pace)
            let restarts = reveal.to != line.width
            reveal.retarget(line.width, at: time, snap: kept == nil)
            if restarts { reveal.omega = pace }
            return Entry(line: line, reveal: reveal)
        }
        block.retarget(window.blockWidth, at: time, snap: snap)
        scroll.retarget(Double(newest.id), at: time, snap: snap)
        // The window holds only the lines that a scroll this close to its target can show.
        let lag = Double(Metrics.scrollLag)
        scroll.from = min(max(scroll.from, scroll.to - lag), scroll.to + lag)
    }

    func pose(at time: Double, in loft: CGSize, still: Bool, leaving: Bool) -> TranscriptPose {
        func now(_ spring: CapsuleSpring) -> Double { still ? spring.to : spring.value(at: time) }
        // A spring that has never started reads NaN, and block and scroll start with the first words.
        let width = entries.isEmpty ? 0 : now(block)
        let block = CGRect(x: (loft.width - width) / 2, y: 0, width: width, height: loft.height)
        let room = CGRect(origin: .zero, size: loft)
            .insetBy(dx: leaving ? 0 : Metrics.sideInset - Metrics.overhang, dy: 0)
        let visible = Double(Metrics.visibleLines)
        let lines = entries.map { entry in
            let slot = now(scroll) - Double(entry.line.id)
            let box = CGRect(
                x: block.minX,
                y: loft.height - Metrics.bottomInset - CGFloat(slot + 1) * Metrics.lineHeight,
                width: entry.line.width,
                height: Metrics.lineHeight
            )
            let written = min(now(entry.reveal), entry.line.width)
            // A written line is not cut at its typeset width, which can be a little narrower than its drawn width.
            let isWritten = written >= entry.line.width - 0.25
            let left = box.minX - Metrics.overhang
            let right = isWritten ? room.maxX : box.minX + written + Metrics.overhang
            let ink = CGRect(x: left, y: box.minY, width: max(right - left, 0), height: box.height)
            let inked = ink.intersection(room)
            let feather = isWritten || inked.maxX < right
                ? 0
                : max(0, min(Metrics.revealFeather, written - entry.reveal.from, entry.reveal.to - written))
            return TranscriptPose.Line(
                text: entry.line,
                box: box,
                inked: inked.isNull ? .zero : inked,
                feather: feather,
                opacity: Curve.smoothstep(-1, 0, slot) * (1 - Curve.smoothstep(visible - 1, visible, slot))
            )
        }
        return TranscriptPose(size: loft, block: block, lines: lines)
    }
}
