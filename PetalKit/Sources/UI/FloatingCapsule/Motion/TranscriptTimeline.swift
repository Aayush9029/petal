import CoreGraphics

struct TranscriptPose: Equatable, Sendable {
    struct Line: Equatable, Sendable {
        var text: TranscriptWindow.Line
        var box: CGRect
        var inked: CGRect
        var feather: CGFloat
        var opacity: Double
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

    static let revealOmegaWithRoom = CapsuleTimeline.sizeOmega * 3

    private var entries: [Entry] = []
    private var epoch = 0
    private var block = CapsuleSpring(0, omega: CapsuleTimeline.sizeOmega)
    private var scroll = CapsuleSpring(0, omega: CapsuleTimeline.sizeOmega)

    var lastStart: Double {
        entries.reduce(max(block.start, scroll.start)) { max($0, $1.reveal.start) }
    }

    mutating func show(_ window: TranscriptWindow, at time: Double, snap: Bool) {
        guard let newest = window.lines.last else { return }
        let snap = snap || entries.isEmpty || window.epoch != epoch
        epoch = window.epoch
        block.retarget(window.blockWidth, at: time, snap: snap)
        let blockWidthNow = block.value(at: time)
        let old = entries
        entries = window.lines.map { line in
            let kept = snap ? nil : old.first { $0.line.id == line.id }?.reveal
            let hasRoom = line.width <= blockWidthNow + Metrics.overhang
            let revealOmega = hasRoom ? Self.revealOmegaWithRoom : CapsuleTimeline.sizeOmega
            var reveal = kept ?? CapsuleSpring(line.width, omega: revealOmega)
            let before = reveal
            reveal.retarget(line.width, at: time, snap: kept == nil)
            if reveal != before {
                reveal.omega = revealOmega
                reveal.from = min(reveal.from, line.width)
            }
            return Entry(line: line, reveal: reveal)
        }
        scroll.retarget(Double(newest.id), at: time, snap: snap)
        scroll.clampFrom(within: Double(Metrics.scrollLag))
    }

    func pose(at time: Double, in loft: CGSize, still: Bool, leaving: Bool) -> TranscriptPose {
        func now(_ spring: CapsuleSpring) -> Double { still ? spring.to : spring.value(at: time) }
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
            let written = now(entry.reveal)
            let isWritten = written >= entry.line.width - Metrics.writtenWithin
            let left = box.minX - Metrics.overhang
            let right = isWritten ? room.maxX : box.minX + written + Metrics.overhang
            let ink = CGRect(x: left, y: room.minY, width: right - left, height: room.height)
            let cut = ink.intersection(room)
            let inked = cut.isNull ? CGRect.zero : cut
            let shown = inked.maxX - Metrics.overhang - box.minX
            let feather = isWritten
                ? 0
                : max(0, min(Metrics.revealFeather, shown - entry.reveal.from, entry.reveal.to - written))
            return TranscriptPose.Line(
                text: entry.line,
                box: box,
                inked: inked,
                feather: feather,
                opacity: Curve.smoothstep(-1, 0, slot) * (1 - Curve.smoothstep(visible - 1, visible, slot))
            )
        }
        return TranscriptPose(size: loft, block: block, lines: lines)
    }
}

private extension CapsuleSpring {
    mutating func clampFrom(within distance: Double) {
        from = min(max(from, to - distance), to + distance)
    }
}
