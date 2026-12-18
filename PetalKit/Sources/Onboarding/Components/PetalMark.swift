import SwiftUI

/// The mark of the app icon, drawn cell by cell so that each column can rise in and then sway like a sound wave.
struct PetalMark: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var start = Date.now

    private static let side: CGFloat = 510
    private static let cell: CGFloat = 60
    private static let columns: [[CGFloat]] = [
        [215],
        [85, 175, 265, 355],
        [0, 90, 180, 270, 360, 450],
        [170, 260],
        [85, 175, 265, 355],
        [215],
    ]

    var body: some View {
        TimelineView(.animation(paused: reduceMotion)) { timeline in
            Canvas { context, size in
                let elapsed = reduceMotion ? 10 : timeline.date.timeIntervalSince(start)
                let scale = size.width / Self.side
                for (index, rows) in Self.columns.enumerated() {
                    let middle = rows.reduce(0, +) / CGFloat(rows.count)
                    for row in rows {
                        let delay = 0.2 + Double(index) * 0.07 + Double(abs(row - middle) / 90) * 0.06
                        let progress = Self.easeOut((elapsed - delay) / 0.5)
                        let sway = sin(elapsed * 2 - Double(index) * 0.8) * 0.07 * Self.easeOut((elapsed - 1.2) / 0.8)
                        let side = Self.cell * scale * (0.25 + 0.75 * progress) * (1 + sway)
                        let center = CGPoint(
                            x: (CGFloat(index) * 90 + Self.cell / 2) * scale,
                            y: (middle + (row - middle) * (1 + sway) + Self.cell / 2) * scale
                        )
                        let rect = CGRect(x: center.x - side / 2, y: center.y - side / 2, width: side, height: side)
                        context.opacity = progress
                        context.fill(Path(roundedRect: rect, cornerRadius: side * 0.12), with: .foreground)
                    }
                }
            }
        }
        .aspectRatio(1, contentMode: .fit)
        .onAppear { start = .now }
        .accessibilityHidden(true)
    }

    private static func easeOut(_ value: Double) -> Double {
        let t = min(max(value, 0), 1)
        return 1 - pow(1 - t, 3)
    }
}

#Preview {
    PetalMark()
        .frame(width: 120)
        .padding(40)
}
