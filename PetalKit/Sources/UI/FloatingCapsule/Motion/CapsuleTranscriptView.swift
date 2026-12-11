import AppKit
import CoreText
import SwiftUI

struct CapsuleTranscriptView: View {
    private typealias Metrics = TranscriptWindow.Metrics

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

    let window: TranscriptWindow
    let tone: Tone

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let scroll = Animation.criticallyDamped(omega: CapsuleTimeline.sizeOmega)
    private static let bandWidth: CGFloat = 120

    var body: some View {
        lineStack
            .overlay {
                switch tone {
                case .refining(let sweep):
                    sweepingBand(sweep).mask { lineStack }
                case .refiningStill:
                    IntelligenceGradient().opacity(0.45).mask { lineStack }
                case .live, .dimmed:
                    EmptyView()
                }
            }
            .opacity(tone == .live ? 1 : 0.6)
            .padding(.bottom, Metrics.bottomInset)
            .animation(reduceMotion ? nil : Self.scroll, value: window.lines.last?.id)
            .animation(reduceMotion ? nil : Self.scroll, value: window.blockWidth)
            .animation(.smooth(duration: 0.3), value: tone == .live)
    }

    private var lineStack: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(window.lines) { line in
                let settled = Text(line.settled).foregroundStyle(.primary.opacity(0.6))
                let fresh = Text(line.fresh).foregroundStyle(.primary.opacity(0.96))
                Text("\(settled)\(fresh)")
                    .lineLimit(1)
                    .fixedSize()
                    .frame(height: Metrics.lineHeight)
                    .opacity(window.shows(line) ? 1 : 0)
                    .transition(.opacity)
            }
        }
        .font(Font(TranscriptWindow.font))
        .frame(width: window.blockWidth, alignment: .leading)
    }

    private func sweepingBand(_ sweep: Double) -> some View {
        IntelligenceGradient()
            .frame(width: Self.bandWidth)
            .mask {
                LinearGradient(colors: [.clear, .black, .clear], startPoint: .leading, endPoint: .trailing)
            }
            .offset(x: (sweep - 0.5) * (window.blockWidth + Self.bandWidth))
    }
}

private extension Animation {
    static func criticallyDamped(omega: Double) -> Animation {
        .interpolatingSpring(stiffness: omega * omega, damping: 2 * omega)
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
