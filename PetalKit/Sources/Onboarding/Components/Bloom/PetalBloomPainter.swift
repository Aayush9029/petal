import SwiftUI

/// Draws the welcome scene as a function of time: a dot grid, a ring that travels through it, and the mark that pops out of it.
struct PetalBloomPainter {
    var time: Double
    var size: CGSize
    var ink: Color
    var sways = true

    static let markSide = 112.0
    static let headerOffset = 122.0
    static let pop = sweepStart + sweepDuration
    static let headerDelay = pop + 0.45
    static let settle = pop + 0.75
    static let settled = 60.0

    static let popTimes: [Double] = Set(cells.map { ($0.delay / 0.04).rounded() * 0.04 }).sorted()

    private static let pitch = 20.0
    private static let dot = 13.0
    private static let ringIndex = 6
    private static let sweepStart = 0.3
    private static let sweepDuration = 0.8
    private static let ringStep = 0.045
    private static let swayStart = pop + 0.9

    private struct Cell {
        var column: Int
        var target: CGPoint
        var origin: CGPoint
        var delay: Double
    }

    private struct GridKey: Hashable {
        var column: Int
        var row: Int
    }

    private static let cells: [Cell] = {
        let columns: [[Double]] = [
            [215], [85, 175, 265, 355], [0, 90, 180, 270, 360, 450], [170, 260], [85, 175, 265, 355], [215],
        ]
        let scale = markSide / 510
        return columns.enumerated().flatMap { column, rows in
            rows.map { row in
                let target = CGPoint(x: (Double(column) * 90 + 30 - 255) * scale, y: (row + 30 - 255) * scale)
                let origin = CGPoint(
                    x: (Double(gridIndex(target.x)) + 0.5) * pitch,
                    y: (Double(gridIndex(target.y)) + 0.5) * pitch
                )
                return Cell(column: column, target: target, origin: origin, delay: pop + hypot(target.x, target.y) * 0.004)
            }
        }
    }()

    private static let taken = Set(cells.map { GridKey(column: gridIndex($0.origin.x), row: gridIndex($0.origin.y)) })

    private static func gridIndex(_ offset: Double) -> Int {
        Int((offset / pitch - 0.5).rounded())
    }

    private var center: CGPoint { CGPoint(x: size.width / 2, y: size.height / 2) }

    func draw(in context: inout GraphicsContext) {
        drawGrid(in: &context)
        drawGlow(in: &context)
        drawCells(in: &context)
    }

    private func drawGrid(in context: inout GraphicsContext) {
        let gridIn = easeOut(time / 0.35)
        let columns = Int((size.width / 2 / Self.pitch).rounded(.up))
        let rows = Int((size.height / 2 / Self.pitch).rounded(.up))
        for column in -columns..<columns {
            for row in -rows..<rows where !Self.taken.contains(GridKey(column: column, row: row)) {
                let dx = (Double(column) + 0.5) * Self.pitch, dy = (Double(row) + 0.5) * Self.pitch
                let distance = hypot(dx, dy)
                let ring = Int((distance / Self.pitch).rounded())
                var light = shockLight(ring: ring)
                if ring == Self.ringIndex {
                    light = max(light, sweepLight(angle: atan2(dy, dx)))
                }
                let wave = wave(distance: distance)
                let alpha = (0.11 * clamp(1 - distance / 430) + 0.62 * light + 0.12 * wave)
                    * headerClearance(dx: dx, dy: dy, column: column, row: row) * gridIn
                guard alpha > 0.004 else { continue }
                let offset = (inhale(distance: distance) + 8 * wave) / distance
                let path = square(
                    at: CGPoint(x: center.x + dx * (1 + offset), y: center.y + dy * (1 + offset)),
                    side: Self.dot * (1 + 0.3 * wave + 0.1 * light)
                )
                if light > 0.02 {
                    context.fill(path, with: .color(ink.opacity(alpha * 0.16)))
                }
                context.stroke(path, with: .color(ink.opacity(alpha)), lineWidth: 1 + 0.5 * light)
            }
        }
    }

    private func drawGlow(in context: inout GraphicsContext) {
        let glow = glow
        guard glow > 0.01 else { return }
        for (radius, opacity) in [(34.0, 0.55), (12.0, 0.75)] {
            context.drawLayer { layer in
                layer.addFilter(.blur(radius: radius))
                layer.opacity = glow * opacity
                for cell in Self.cells {
                    let state = state(of: cell)
                    guard state.fill > 0 else { continue }
                    layer.fill(square(at: state.position, side: state.side * 1.5), with: .color(.white.opacity(state.fill)))
                }
            }
        }
    }

    private func drawCells(in context: inout GraphicsContext) {
        let gridIn = easeOut(time / 0.35)
        for cell in Self.cells {
            let state = state(of: cell)
            let path = square(at: state.position, side: state.side)
            context.stroke(path, with: .color(ink.opacity(0.11 * gridIn * (1 - state.fill))), lineWidth: 1)
            if state.fill > 0 {
                context.fill(path, with: .color(ink.opacity(state.fill)))
            }
        }
    }

    private func state(of cell: Cell) -> (position: CGPoint, side: Double, fill: Double) {
        let local = time - cell.delay
        let distance = hypot(cell.origin.x, cell.origin.y)
        let pull = 1 + inhale(distance: distance) / distance
        let start = CGPoint(x: cell.origin.x * pull, y: cell.origin.y * pull)
        guard local > 0 else {
            return (CGPoint(x: center.x + start.x, y: center.y + start.y), Self.dot, 0)
        }
        let move = easeOut(local / 0.5)
        let sway = sways
            ? sin(time * 2 - Double(cell.column) * 0.8) * 0.07 * easeOut((time - Self.swayStart) / 0.8)
            : 0
        let position = CGPoint(
            x: center.x + start.x + (cell.target.x - start.x) * move,
            y: center.y + start.y + (cell.target.y - start.y) * move + cell.target.y * sway
        )
        let burst = 0.4 * sin(.pi * clamp(local / 0.35)) * (1 - move)
        let side = Self.dot * (0.5 + 0.5 * spring(local / 0.8) + burst) * (1 + sway)
        return (position, side, easeOut(local / 0.12))
    }

    private var glow: Double {
        let local = time - Self.pop
        guard local > 0 else { return 0 }
        let rest = 0.13
        return clamp(local / 0.12) * (rest + (1 - rest) * exp(-max(0, local - 0.12) / 0.55))
    }

    /// The grid fades out under the header through a capsule with a noisy edge, so that no straight line cuts the dots.
    private func headerClearance(dx: Double, dy: Double, column: Int, row: Int) -> Double {
        let radius = 32.0
        let across = max(abs(dx) - (215 - radius), 0)
        let edge = hypot(across, dy - Self.headerOffset) - radius
        let grain = sin(Double(column) * 127.1 + Double(row) * 311.7) * 43758.5453
        let noise = (grain - grain.rounded(.down) - 0.5) * 38 + sin(Double(column) * 0.9 + Double(row) * 1.7) * 9
        let fade = clamp((edge + noise + 12) / 60)
        return 0.18 + 0.82 * fade * fade * (3 - 2 * fade)
    }

    private func sweepLight(angle: Double) -> Double {
        let progress = (time - Self.sweepStart) / Self.sweepDuration
        guard progress > 0 else { return 0 }
        let head = 2 * Double.pi * pow(clamp(progress), 2)
        var offset = (angle + .pi / 2).truncatingRemainder(dividingBy: 2 * .pi)
        if offset < 0 { offset += 2 * .pi }
        guard head >= offset else { return 0 }
        let trail = 0.38 + 0.62 * exp(-(head - offset) / 1.1)
        return trail * (1 - easeOut((time - Self.pop) / 0.5))
    }

    private func shockLight(ring: Int) -> Double {
        let local = time - Self.pop
        guard local >= 0 else { return 0 }
        if ring < Self.ringIndex {
            return 0.2 * exp(-local / 0.12)
        }
        let arrival = Double(ring - Self.ringIndex) * Self.ringStep
        guard local >= arrival else { return 0 }
        let reach = max(0, 1 - Double(ring - Self.ringIndex) / 15)
        return exp(-(local - arrival) / 0.055) * reach
    }

    private func wave(distance: Double) -> Double {
        let local = time - Self.pop
        guard local > 0 else { return 0 }
        let front = Double(Self.ringIndex) * Self.pitch - 30 + local * Self.pitch / Self.ringStep
        let reach = max(0, 1 - (front - 100) / 420)
        return exp(-pow((distance - front) / 34, 2)) * reach
    }

    private func inhale(distance: Double) -> Double {
        guard distance < 150 else { return 0 }
        let local = time - Self.pop
        let amount = local < 0
            ? pow(clamp((time - Self.sweepStart) / Self.sweepDuration), 2)
            : exp(-local / 0.06)
        return -4 * amount * (1 - distance / 150)
    }

    private func square(at point: CGPoint, side: Double) -> Path {
        Path(
            roundedRect: CGRect(x: point.x - side / 2, y: point.y - side / 2, width: side, height: side),
            cornerRadius: side * 0.2
        )
    }

    private func clamp(_ value: Double) -> Double { min(max(value, 0), 1) }
    private func easeOut(_ value: Double) -> Double { 1 - pow(1 - clamp(value), 3) }
    private func spring(_ value: Double) -> Double {
        value <= 0 ? 0 : 1 - exp(-5 * value) * cos(10 * value)
    }
}
