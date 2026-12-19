import SwiftUI

extension IsoPainter {
    static let sheet = IsoBox(x: 0, y: 0, w: 62, d: 84, h: 4, r: 5)
    static let rawLines: [Double] = [0.95, 0.55, 1, 0.7, 0.9, 0.4, 0.85]
    static let longLines: [Double] = [1, 1, 0.6, 1, 0.8]
    static let shortLines: [Double] = [1, 0.7]

    enum Text {
        /// Uneven, wavy lines: the transcript as it was said.
        case raw
        /// Straight lines in the line colour.
        case plain([Double])
        /// Straight lines in the accent colour, which write themselves in while the drawing moves.
        case written([Double])
    }

    func sheet(at x: Double, y: Double = 0, depth: Double = IsoPainter.sheet.d, text: Text, isGhost: Bool = false, in context: inout GraphicsContext) {
        var box = Self.sheet
        box.x = x
        box.y = y
        box.d = depth
        solid(box, isGhost ? .ghost : .sheen, in: &context)
        let z = box.z + box.h
        let lengths: [Double] = switch text {
        case .raw: Self.rawLines
        case let .plain(lengths), let .written(lengths): lengths
        }
        let step = lengths.count > 1 ? (box.d - 28) / Double(lengths.count - 1) : 0
        for (index, length) in lengths.enumerated() {
            let lineY = box.y + 14 + Double(index) * step
            let start = box.x + 10
            var end = start + (box.w - 20) * length
            var opacity = 1.0
            if case .written = text, !isGhost, time > 0 {
                let phase = time.truncatingRemainder(dividingBy: 4.5) - Double(index) * 0.16
                end = start + (end - start) * min(max(phase / 1.0, 0), 1)
                opacity = 1 - min(max((phase - 3.6) / 0.6, 0), 1)
            }
            var points: [(Double, Double, Double)] = [(start, lineY, z), (end, lineY, z)]
            if case .raw = text {
                points = (0 ... 8).map { step in
                    let u = Double(step) / 8
                    return (start + (end - start) * u, lineY + sin(u * .pi * 2.5 + Double(index)) * 1.6, z)
                }
            }
            let color: Color = if isGhost { palette.etch } else if case .written = text { palette.accent } else { palette.edge }
            context.opacity = opacity
            stroke(path(points), color, dashes: isGhost, in: &context)
            context.opacity = 1
        }
    }

    /// A sheet with a sound wave on its top. The strokes change length while the drawing moves.
    func waveform(at x: Double, isGhost: Bool = false, in context: inout GraphicsContext) {
        var box = Self.sheet
        box.x = x
        solid(box, isGhost ? .ghost : .sheen, in: &context)
        let z = box.z + box.h
        let middle = box.y + box.d / 2
        for (index, length) in [10.0, 24, 40, 56, 34, 48, 20, 10].enumerated() {
            let lineX = box.x + 10 + Double(index) * ((box.w - 20) / 7)
            let breath = time > 0 && !isGhost ? 0.75 + 0.25 * sin(time * 4.2 + Double(index) * 0.96) : 1
            let half = length * breath / 2
            stroke(path([(lineX, middle - half, z), (lineX, middle + half, z)]), isGhost ? palette.etch : palette.accent, dashes: isGhost, in: &context)
        }
    }

    /// A line on the ground from one part to the next, with an arrow head and a travelling dot.
    func flow(from: Double, to: Double, y: Double = 42, in context: inout GraphicsContext) {
        stroke(path([(from, y, 0), (to, y, 0)]), palette.edge, in: &context)
        stroke(path([(to - 6, y - 4, 0), (to, y, 0), (to - 6, y + 4, 0)]), palette.edge, in: &context)
        traveller(along: [(from, y, 0), (to, y, 0)], seconds: 1.6, in: &context)
    }
}
