import SwiftUI

/// One frame of the burst. `page` and `textArea` are relative to the center of the mark.
struct PetalBurstFrame: View {
    var time: Double
    var side: Double
    var ink: Color
    var page: CGRect
    var textArea: CGRect

    var body: some View {
        Canvas { context, size in
            let scale = side / PetalBloomPainter.markSide
            let toPainter = CGAffineTransform(scaleX: 1 / scale, y: 1 / scale)
            context.scaleBy(x: scale, y: scale)
            PetalBloomPainter(
                time: time,
                size: size.applying(toPainter),
                ink: ink,
                sways: false,
                burst: .init(page: page.applying(toPainter), textArea: textArea.applying(toPainter))
            )
            .draw(in: &context)
        }
        .frame(width: 2 * max(-page.minX, page.maxX), height: 2 * max(-page.minY, page.maxY))
    }
}
