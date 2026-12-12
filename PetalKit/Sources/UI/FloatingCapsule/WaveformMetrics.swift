import CoreGraphics

struct WaveformMetrics {
    let cell: CGFloat
    let gapX: CGFloat
    let pitchY: CGFloat
    let corner: CGFloat
    let inactiveCellOpacity: Double

    var pitchX: CGFloat { cell + gapX }

    func width(bars: Int) -> CGFloat {
        CGFloat(bars) * cell + CGFloat(max(bars - 1, 0)) * gapX
    }

    func height(rows: Int) -> CGFloat {
        cell + CGFloat(max(rows - 1, 0)) * pitchY
    }

    static let standard = WaveformMetrics(
        cell: 2,
        gapX: 2,
        pitchY: 3,
        corner: 1,
        inactiveCellOpacity: 0
    )

    static let floatingRecording = WaveformMetrics(
        cell: 2,
        gapX: 2,
        pitchY: 3,
        corner: 1,
        inactiveCellOpacity: 0
    )

    static let floating = WaveformMetrics(
        cell: 2,
        gapX: 2,
        pitchY: 3,
        corner: 1,
        inactiveCellOpacity: 0.2
    )

    static let capsuleBars = 37
    static let capsuleMargin: CGFloat = 26

    static func capsuleBars(forRowWidth width: CGFloat) -> Int {
        max(capsuleBars, Int((width - 2 * capsuleMargin + floating.gapX) / floating.pitchX))
    }

    static func fittedCapsuleBars(of bars: Int, inRowWidth width: CGFloat) -> Int {
        let hiddenPairs = max(bars - capsuleBars(forRowWidth: width), 0) / 2
        return bars - 2 * hiddenPairs
    }
}
