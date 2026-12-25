import SwiftUI

/// Draws the welcome scene as a function of time: a dot grid, a ring that travels through it, and the mark that pops out of it.
struct PetalBloomPainter {
    /// The mark breaks into the grid, pops out of it again, and the grid leaves. The first and the last frame are the bare mark.
    /// Both areas are relative to the center of the mark.
    struct Burst {
        var page: CGRect
        var textArea: CGRect
    }

    var time: Double
    var size: CGSize
    var ink: Color
    var sways = true
    var burst: Burst?

    static let markSide = 112.0
    static let headerOffset = 122.0
    static let pop = sweepStart + sweepDuration
    static let headerDelay = pop + 0.45
    static let settle = pop + 0.75
    static let settled = 60.0
    static let burstDuration = pop + 1.7
    private static let headerArea = CGRect(x: -215, y: headerOffset - 32, width: 430, height: 64)

    static func ink(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark ? .white : Color(red: 0.11, green: 0.11, blue: 0.12)
    }

    static let popTimes: [Double] = Set(cells.map { ($0.delay / 0.04).rounded() * 0.04 }).sorted()

    private static let pitch = 20.0
    private static let dot = 13.0
    private static let ringIndex = 6
    private static let sweepStart = 0.3
    private static let sweepDuration = 0.8
    private static let ringStep = 0.045
    private static let swayStart = pop + 0.9
    private static let openingSpeed = 900.0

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
        let columns = Int((size.width / 2 / Self.pitch).rounded(.up))
        let rows = Int((size.height / 2 / Self.pitch).rounded(.up))
        for column in -columns..<columns {
            for row in -rows..<rows where !Self.taken.contains(GridKey(column: column, row: row)) {
                let dx = (Double(column) + 0.5) * Self.pitch, dy = (Double(row) + 0.5) * Self.pitch
                let distance = hypot(dx, dy)
                let presence = gridPresence(distance: distance) * edgeClearance(dx: dx, dy: dy)
                guard presence > 0 else { continue }
                let ring = Int((distance / Self.pitch).rounded())
                var light = shockLight(ring: ring)
                if ring == Self.ringIndex {
                    light = max(light, sweepLight(angle: atan2(dy, dx)))
                }
                light = max(light, openingLight(distance: distance))
                let wave = wave(distance: distance)
                let alpha = (0.11 * clamp(1 - distance / 430) + 0.62 * light + 0.12 * wave)
                    * textClearance(dx: dx, dy: dy, column: column, row: row) * presence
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
        for cell in Self.cells {
            let state = state(of: cell)
            let path = square(at: state.position, side: state.side)
            let presence = gridPresence(distance: hypot(cell.origin.x, cell.origin.y))
            context.stroke(path, with: .color(ink.opacity(0.11 * presence * (1 - state.fill))), lineWidth: 1)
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
            let fold = burst == nil ? 1 : smooth((time - hypot(cell.target.x, cell.target.y) * 0.002) / 0.3)
            let position = CGPoint(
                x: center.x + cell.target.x + (start.x - cell.target.x) * fold,
                y: center.y + cell.target.y + (start.y - cell.target.y) * fold
            )
            return (position, Self.dot * (1 - 0.45 * sin(.pi * fold)), 1 - fold)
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
        let light = clamp(local / 0.12) * (rest + (1 - rest) * exp(-max(0, local - 0.12) / 0.55))
        return burst == nil ? light : light * (1 - smooth((local - 0.5) / 0.9))
    }

    /// In a burst the grid opens from the mark outward, and leaves in the same direction behind the shock wave.
    private func gridPresence(distance: Double) -> Double {
        guard burst != nil else { return easeOut(time / 0.35) }
        return easeOut((time - distance / Self.openingSpeed) / 0.35) * (1 - smooth((time - Self.pop - 0.45 - distance / 800) / 0.5))
    }

    private func openingLight(distance: Double) -> Double {
        guard burst != nil, time < Self.pop else { return 0 }
        return 0.34 * exp(-pow((distance - time * Self.openingSpeed) / 34, 2)) * clamp(1 - distance / 420)
    }

    private func edgeClearance(dx: Double, dy: Double) -> Double {
        guard let page = burst?.page else { return 1 }
        let edge = min(dx - page.minX, page.maxX - dx, dy - page.minY, page.maxY - dy)
        return smooth((edge - 4) / 40)
    }

    /// The grid fades out under the text through a rounded area with a noisy edge, so that no straight line cuts the dots.
    private func textClearance(dx: Double, dy: Double, column: Int, row: Int) -> Double {
        let radius = 32.0
        let textArea = burst?.textArea ?? Self.headerArea
        let across = max(abs(dx - textArea.midX) - (textArea.width / 2 - radius), 0)
        let down = max(abs(dy - textArea.midY) - (textArea.height / 2 - radius), 0)
        let edge = hypot(across, down) - radius
        let grain = sin(Double(column) * 127.1 + Double(row) * 311.7) * 43758.5453
        let noise = (grain - grain.rounded(.down) - 0.5) * 38 + sin(Double(column) * 0.9 + Double(row) * 1.7) * 9
        let fade = clamp((edge + noise + 12) / 60)
        let floor = burst == nil ? 0.18 : 0.09
        return floor + (1 - floor) * smooth(fade)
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
    private func smooth(_ value: Double) -> Double {
        let t = clamp(value)
        return t * t * (3 - 2 * t)
    }
    private func easeOut(_ value: Double) -> Double { 1 - pow(1 - clamp(value), 3) }
    private func spring(_ value: Double) -> Double {
        value <= 0 ? 0 : 1 - exp(-5 * value) * cos(10 * value)
    }
}
