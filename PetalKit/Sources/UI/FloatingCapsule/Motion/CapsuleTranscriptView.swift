import AppKit
import CoreText
import SwiftUI

struct CapsuleTranscriptView: View {
    enum Tone: Equatable, Sendable {
        case live
        case dimmed
        case refining(sweep: Double)
        case refiningStill

        static let sweepPeriod = 1.5

        init(phase: FloatingCapsuleState.Phase, time: Double, reduceMotion: Bool) {
            if phase == .refining {
                self = reduceMotion
                    ? .refiningStill
                    : .refining(sweep: (time / Self.sweepPeriod).truncatingRemainder(dividingBy: 1))
            } else if phase.isProcessing || !phase.showsTranscript {
                self = .dimmed
            } else {
                self = .live
            }
        }
    }

    let pose: TranscriptPose
    let tone: Tone

    private static let bandWidth: CGFloat = 120

    var body: some View {
        ink
            .overlay {
                switch tone {
                case .refining(let sweep):
                    sweepingBand(sweep).mask { ink }
                case .refiningStill:
                    IntelligenceGradient().frame(width: pose.block.width).opacity(0.45).mask { ink }
                case .live, .dimmed:
                    EmptyView()
                }
            }
            .opacity(tone == .live ? 1 : 0.6)
            .animation(.smooth(duration: 0.3), value: tone == .live)
    }

    // A Canvas keeps no view per line, so SwiftUI has no drawing of a line to cross-fade or insert.
    // It has a fixed size even as a mask, where it is laid out in the sweep's narrower frame.
    private var ink: some View {
        Canvas { context, size in
            // Rounded from the loft's bottom centre, which does not move as the loft resizes, so words keep their pixels.
            let shift = CGSize(width: (size.width - pose.size.width) / 2, height: size.height - pose.size.height)
            let scale = context.environment.displayScale
            func snapped(_ value: CGFloat) -> CGFloat { (value * scale).rounded() / scale }
            for line in pose.lines where line.opacity > 0 && !line.inked.isEmpty {
                var layer = context
                layer.opacity = line.opacity
                let inked = line.inked.offsetBy(dx: shift.width, dy: shift.height)
                if line.feather > 0 {
                    layer.clipToLayer { mask in
                        mask.fill(Path(inked), with: .linearGradient(
                            Gradient(colors: [.black, .clear]),
                            startPoint: CGPoint(x: inked.maxX - line.feather, y: 0),
                            endPoint: CGPoint(x: inked.maxX, y: 0)
                        ))
                    }
                } else {
                    layer.clip(to: Path(inked))
                }
                let text = layer.resolve(Self.text(line.text))
                let height = text.measure(in: CGSize(width: CGFloat.infinity, height: .infinity)).height
                let origin = CGPoint(
                    x: snapped(line.box.minX + shift.width),
                    y: snapped(line.box.midY - height / 2 + shift.height)
                )
                layer.draw(text, at: origin, anchor: .topLeading)
            }
        }
        .frame(width: TranscriptWindow.Metrics.maxFootprint.width, height: TranscriptWindow.Metrics.maxFootprint.height)
    }

    private static func text(_ line: TranscriptWindow.Line) -> Text {
        let settled = Text(line.settled).foregroundStyle(.primary.opacity(0.6))
        let fresh = Text(line.fresh).foregroundStyle(.primary.opacity(0.96))
        return Text("\(settled)\(fresh)").font(Font(TranscriptWindow.font))
    }

    private func sweepingBand(_ sweep: Double) -> some View {
        IntelligenceGradient()
            .frame(width: Self.bandWidth)
            .mask {
                LinearGradient(colors: [.clear, .black, .clear], startPoint: .leading, endPoint: .trailing)
            }
            .offset(x: (sweep - 0.5) * (pose.block.width + Self.bandWidth))
    }
}

extension TranscriptWindow {
    static var font: CTFont { NSFont.systemFont(ofSize: 12, weight: .medium) as CTFont }

    static func typeset(_ text: Substring) -> [Cut] {
        let attributed = NSAttributedString(string: String(text), attributes: [.font: font])
        let typesetter = CTTypesetterCreateWithAttributedString(attributed)
        var cuts: [Cut] = []
        var start = 0
        var end = text.startIndex
        while start < attributed.length {
            let count = max(CTTypesetterSuggestLineBreak(typesetter, start, Double(Metrics.maxLineWidth)), 1)
            let line = CTTypesetterCreateLine(typesetter, CFRange(location: start, length: count))
            let width = CTLineGetTypographicBounds(line, nil, nil, nil) - CTLineGetTrailingWhitespaceWidth(line)
            start += count
            end = text.utf16.index(end, offsetBy: count)
            cuts.append(Cut(end: end, width: width))
        }
        return cuts
    }
}
