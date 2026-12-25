import SwiftUI
import UI

/// Progress in the dots of the menu bar icon.
struct DottedProgressBar: View {
    private static let rows = 3
    private static let height = CGFloat(rows - 1) * PixelEQ.pitchY + PixelEQ.cell

    let fraction: Double

    var body: some View {
        Canvas { context, size in
            let pitchX = PixelEQ.cell + PixelEQ.gapX
            let columns = Int((size.width + PixelEQ.gapX) / pitchX)
            let inset = (size.width - CGFloat(columns) * pitchX + PixelEQ.gapX) / 2
            let litCount = Int((min(max(fraction, 0), 1) * Double(columns * Self.rows)).rounded())
            var lit = Path()
            var unlit = Path()
            for index in 0 ..< columns * Self.rows {
                let (column, row) = index.quotientAndRemainder(dividingBy: Self.rows)
                let dot = CGRect(
                    x: inset + CGFloat(column) * pitchX,
                    y: size.height - PixelEQ.cell - CGFloat(row) * PixelEQ.pitchY,
                    width: PixelEQ.cell,
                    height: PixelEQ.cell
                )
                let corner = CGSize(width: PixelEQ.corner, height: PixelEQ.corner)
                if index < litCount {
                    lit.addRoundedRect(in: dot, cornerSize: corner)
                } else {
                    unlit.addRoundedRect(in: dot, cornerSize: corner)
                }
            }
            context.fill(unlit, with: .style(.primary.opacity(0.16)))
            context.fill(lit, with: .style(.primary))
        }
        .frame(height: Self.height)
        .accessibilityHidden(true)
    }
}

#Preview {
    VStack(spacing: 16) {
        DottedProgressBar(fraction: 0)
        DottedProgressBar(fraction: 0.42)
        DottedProgressBar(fraction: 1)
    }
    .padding()
    .frame(width: 312)
}
