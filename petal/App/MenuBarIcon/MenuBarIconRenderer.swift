import AppKit
import UI

enum MenuBarIconRenderer {
    private static let grid = 9
    private static let canvas: CGFloat = 18

    // The source artwork already includes its own margin.
    private static let contentInset: CGFloat = 0.02

    static let idlePetal: NSImage? = {
        guard let base = NSImage(named: "menuBarPetal") else { return nil }
        let size = NSSize(width: canvas, height: canvas)
        let inset = canvas * contentInset
        let image = NSImage(size: size, flipped: false) { _ in
            base.draw(in: NSRect(x: inset, y: inset, width: canvas - 2 * inset, height: canvas - 2 * inset))
            return true
        }
        image.isTemplate = true
        return image
    }()

    static let dropTarget = image(cells: [
        Cell(col: 4, row: 2),
        Cell(col: 4, row: 3),
        Cell(col: 2, row: 4),
        Cell(col: 3, row: 4),
        Cell(col: 4, row: 4),
        Cell(col: 5, row: 4),
        Cell(col: 6, row: 4),
        Cell(col: 4, row: 5),
        Cell(col: 4, row: 6),
    ])

    static func recording(level: Double) -> NSImage {
        let power = pow(max(0, min(1, level)), 1.25) * 0.94
        return barsImage(values: recordingProfile.map { $0 * power })
    }

    static func working(tick: Int) -> NSImage {
        let values = (0..<recordingProfile.count).map { index in
            0.5 + 0.5 * sin(Double(tick) * 0.3 + Double(index) * 1.1)
        }
        return barsImage(values: values)
    }

    static let error = image(cells: [
        Cell(col: 4, row: 1),
        Cell(col: 4, row: 2),
        Cell(col: 4, row: 3),
        Cell(col: 4, row: 4),
        Cell(col: 4, row: 6),
    ])

    private struct Cell {
        let col: Int
        let row: Int
    }

    private static let recordingProfile: [Double] = [0.46, 0.78, 1.0, 0.6]

    /// Four bars with three heights each give at most 81 images, so each one is drawn once.
    private static var barsImages: [[Int]: NSImage] = [:]

    private static func barsImage(values: [Double]) -> NSImage {
        let heights = values.map { PixelEQ.litHalf($0, maxHalf: 2) }
        if let image = barsImages[heights] { return image }
        let image = barsImage(heights: heights)
        barsImages[heights] = image
        return image
    }

    private static func barsImage(heights: [Int]) -> NSImage {
        let size = NSSize(width: canvas, height: canvas)
        let count = heights.count
        let cell = PixelEQ.cell
        let gapX = PixelEQ.gapX
        let pitchY = PixelEQ.pitchY
        let corner = PixelEQ.corner
        let blockWidth = CGFloat(count) * cell + CGFloat(count - 1) * gapX
        let startX = (canvas - blockWidth) / 2
        let centerY = canvas / 2

        let image = NSImage(size: size, flipped: false) { _ in
            NSColor.black.setFill()
            for (index, litHalf) in heights.enumerated() {
                let x = startX + CGFloat(index) * (cell + gapX)
                for half in 0...litHalf {
                    let centers = half == 0
                        ? [centerY]
                        : [centerY - CGFloat(half) * pitchY, centerY + CGFloat(half) * pitchY]
                    for cy in centers {
                        let square = NSRect(x: x, y: cy - cell / 2, width: cell, height: cell)
                        NSBezierPath(roundedRect: square, xRadius: corner, yRadius: corner).fill()
                    }
                }
            }
            return true
        }
        image.isTemplate = true
        return image
    }

    private static func image(cells: [Cell]) -> NSImage {
        let size = NSSize(width: canvas, height: canvas)
        let pitch = canvas / CGFloat(grid)
        let dot = pitch * 0.82
        let corner = dot * 0.28

        let image = NSImage(size: size, flipped: false) { _ in
            NSColor.black.setFill()
            for cell in cells {
                let originX = CGFloat(cell.col) * pitch + (pitch - dot) / 2
                let flippedRow = CGFloat(grid - 1 - cell.row)
                let originY = flippedRow * pitch + (pitch - dot) / 2
                let square = NSRect(x: originX, y: originY, width: dot, height: dot)
                NSBezierPath(roundedRect: square, xRadius: corner, yRadius: corner).fill()
            }
            return true
        }
        image.isTemplate = true
        return image
    }
}
