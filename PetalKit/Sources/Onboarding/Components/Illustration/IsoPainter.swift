import SwiftUI

/// Draws isometric solids and lines into a canvas. Only the faces that face the viewer are painted.
struct IsoPainter {
    let projection: IsoProjection
    let palette: IsoPalette
    /// Seconds since the drawing appeared. It stays 0 when motion is off.
    let time: Double

    static let lineWidth: CGFloat = 1.25

    enum Tone {
        case plain
        case sheen
        case accent
        case tint(IsoTint)
        case ghost
    }

    private struct OutlinePoint {
        var x: Double
        var y: Double
        /// The direction of the outward normal, in radians.
        var angle: Double
    }

    private func outline(_ box: IsoBox) -> [OutlinePoint] {
        let r = min(box.r, box.w / 2, box.d / 2)
        let centers = [
            (box.x + box.w - r, box.y + box.d - r),
            (box.x + r, box.y + box.d - r),
            (box.x + r, box.y + r),
            (box.x + box.w - r, box.y + r),
        ]
        let steps = r > 0 ? 6 : 1
        var points: [OutlinePoint] = []
        for (quadrant, center) in centers.enumerated() {
            for step in 0 ... steps {
                let angle = (Double(quadrant) + Double(step) / Double(steps)) * .pi / 2
                points.append(OutlinePoint(x: center.0 + r * cos(angle), y: center.1 + r * sin(angle), angle: angle))
            }
        }
        return points
    }

    func solid(_ box: IsoBox, _ tone: Tone = .plain, frontEdge: Bool = true, in context: inout GraphicsContext) {
        let points = outline(box)
        let low = points.map { projection.point($0.x, $0.y, box.z) }
        let high = points.map { projection.point($0.x, $0.y, box.z + box.h) }
        var left = Path()
        var right = Path()
        var edges = Path()
        var isVisible = [Bool](repeating: false, count: points.count)
        for index in points.indices {
            let next = (index + 1) % points.count
            let middle = next == 0 ? 2 * .pi : (points[index].angle + points[next].angle) / 2
            guard cos(middle - .pi / 4) > 1e-6 else { continue }
            isVisible[index] = true
            var wall = Path()
            wall.addLines([low[index], low[next], high[next], high[index]])
            wall.closeSubpath()
            if sin(middle - .pi / 4) > 0 { left.addPath(wall) } else { right.addPath(wall) }
            edges.move(to: low[index])
            edges.addLine(to: low[next])
        }
        var uprights: [Int] = []
        for index in points.indices {
            let previous = (index + points.count - 1) % points.count
            if isVisible[index] != isVisible[previous] { uprights.append(index) }
        }
        if frontEdge, let corner = points.indices.min(by: { abs(points[$0].angle - .pi / 4) < abs(points[$1].angle - .pi / 4) }) {
            uprights.append(corner)
        }
        for index in uprights {
            edges.move(to: low[index])
            edges.addLine(to: high[index])
        }
        var top = Path()
        top.addLines(high)
        top.closeSubpath()

        if case .ghost = tone {
            let style = dashed
            context.stroke(edges, with: .color(palette.edge), style: style)
            context.stroke(top, with: .color(palette.edge), style: style)
            return
        }
        let shades = shading(tone, top: top, left: left, right: right)
        context.fill(left, with: shades.left)
        context.fill(right, with: shades.right)
        context.stroke(left, with: .color(shades.edge), style: line)
        context.stroke(right, with: .color(shades.edge), style: line)
        context.stroke(edges, with: .color(shades.edge), style: line)
        context.fill(top, with: shades.top)
        context.stroke(top, with: .color(shades.edge), style: line)
    }

    private func shading(
        _ tone: Tone, top: Path, left: Path, right: Path
    ) -> (top: GraphicsContext.Shading, left: GraphicsContext.Shading, right: GraphicsContext.Shading, edge: Color) {
        switch tone {
        case .plain, .ghost:
            (.color(palette.top), .color(palette.left), .color(palette.right), palette.edge)
        case .sheen:
            (gradient(palette.sheen, over: top, diagonal: true), .color(palette.left), .color(palette.right), palette.edge)
        case .accent:
            (.color(palette.accentTop), .color(palette.accentLeft), .color(palette.accentRight), palette.accent)
        case let .tint(tint):
            (gradient(tint.top, over: top, diagonal: true), gradient(tint.left, over: left), gradient(tint.right, over: right), palette.edge)
        }
    }

    func gradient(_ colors: [Color], over path: Path, diagonal: Bool = false, vertical: Bool = false) -> GraphicsContext.Shading {
        let bounds = path.boundingRect
        let end = vertical
            ? CGPoint(x: bounds.minX, y: bounds.maxY)
            : CGPoint(x: bounds.maxX, y: diagonal ? bounds.maxY : bounds.minY)
        return .linearGradient(Gradient(colors: colors), startPoint: bounds.origin, endPoint: end)
    }

    var line: StrokeStyle {
        StrokeStyle(lineWidth: Self.lineWidth, lineCap: .round, lineJoin: .round)
    }

    /// Dashes that march along the line while the drawing moves.
    var dashed: StrokeStyle {
        StrokeStyle(lineWidth: Self.lineWidth, lineCap: .round, lineJoin: .round, dash: [3, 3], dashPhase: time * 5.5)
    }

    func path(_ points: [(Double, Double, Double)]) -> Path {
        var path = Path()
        path.addLines(points.map { projection.point($0.0, $0.1, $0.2) })
        return path
    }

    func stroke(_ path: Path, _ color: Color, dashes: Bool = false, in context: inout GraphicsContext) {
        context.stroke(path, with: .color(color), style: dashes ? dashed : line)
    }

    /// A dot that travels along a route in `seconds`, again and again. Without motion there is no dot.
    func traveller(along route: [(Double, Double, Double)], seconds: Double, in context: inout GraphicsContext) {
        guard time > 0, route.count > 1 else { return }
        let points = route.map { projection.point($0.0, $0.1, $0.2) }
        let lengths = zip(points, points.dropFirst()).map { hypot($1.x - $0.x, $1.y - $0.y) }
        var distance = (time / seconds).truncatingRemainder(dividingBy: 1) * lengths.reduce(0, +)
        for (index, length) in lengths.enumerated() {
            if distance <= length || index == lengths.count - 1 {
                let fraction = length > 0 ? min(distance / length, 1) : 0
                let point = CGPoint(
                    x: points[index].x + (points[index + 1].x - points[index].x) * fraction,
                    y: points[index].y + (points[index + 1].y - points[index].y) * fraction
                )
                context.fill(Path(ellipseIn: CGRect(x: point.x - 2.4, y: point.y - 2.4, width: 4.8, height: 4.8)), with: .color(palette.accent))
                return
            }
            distance -= length
        }
    }

    /// A slow rise and fall, in world units, for a part that floats.
    var bob: Double {
        time > 0 ? (1 - cos(time * 2 * .pi / 3.2)) / 2 * 2.5 / max(projection.scale, 0.01) : 0
    }
}
