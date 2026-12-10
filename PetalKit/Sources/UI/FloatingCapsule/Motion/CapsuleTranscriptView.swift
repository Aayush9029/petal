import AppKit
import CoreText
import SwiftUI

/// The words above the capsule's row. A function of its inputs, so a render test can freeze any moment.
struct CapsuleTranscriptView: View {
    private typealias Metrics = TranscriptWindow.Metrics

    enum Tone: Equatable, Sendable {
        case live
        case dimmed
        /// `sweep` is the band's progress across the words, 0 to 1. `nil` under Reduce Motion,
        /// where the colours cover all the words evenly, as `orbitLight` does.
        case refining(sweep: Double?)

        static let sweepPeriod = 1.5

        init(phase: FloatingCapsuleState.Phase, time: Double, reduceMotion: Bool) {
            if phase == .refining {
                self = .refining(
                    sweep: reduceMotion ? nil : (time / Self.sweepPeriod).truncatingRemainder(dividingBy: 1)
                )
            } else if phase.isProcessing || !phase.showsTranscript {
                // Outside the transcript phases the words are on screen only while the glass closes over them.
                self = .dimmed
            } else {
                self = .live
            }
        }
    }

    let lines: [TranscriptWindow.Line]
    let blockWidth: CGFloat
    let tone: Tone

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    // The timeline's size springs use omega 11. Stiffness is omega squared, damping twice omega.
    private static let scroll = Animation.interpolatingSpring(stiffness: 121, damping: 22)
    private static let bandWidth: CGFloat = 120

    var body: some View {
        lineStack
            .overlay {
                if case .refining(let sweep) = tone {
                    band(sweep).mask { lineStack }
                }
            }
            .opacity(tone == .live ? 1 : 0.6)
            .padding(.bottom, Metrics.bottomInset)
            .animation(reduceMotion ? nil : Self.scroll, value: lines.last?.id)
            .animation(reduceMotion ? nil : Self.scroll, value: blockWidth)
            .animation(.smooth(duration: 0.3), value: tone == .live)
    }

    /// Each line is its own one-line `Text`, so SwiftUI cannot wrap differently from the window's cuts.
    private var lineStack: some View {
        let newest = lines.last?.id ?? 0
        return VStack(alignment: .leading, spacing: 0) {
            ForEach(lines) { line in
                let settled = Text(line.settled).foregroundStyle(.primary.opacity(0.6))
                let fresh = Text(line.fresh).foregroundStyle(.primary.opacity(0.96))
                Text("\(settled)\(fresh)")
                    .lineLimit(1)
                    .fixedSize()
                    .frame(height: Metrics.lineHeight)
                    .opacity(newest - line.id < Metrics.visibleLines ? 1 : 0)
                    .transition(.opacity)
            }
        }
        .font(Font(TranscriptWindow.font))
        .frame(width: blockWidth, alignment: .leading)
    }

    @ViewBuilder
    private func band(_ sweep: Double?) -> some View {
        if let sweep {
            IntelligenceGradient()
                .frame(width: Self.bandWidth)
                .mask {
                    LinearGradient(colors: [.clear, .black, .clear], startPoint: .leading, endPoint: .trailing)
                }
                .offset(x: (sweep - 0.5) * (blockWidth + Self.bandWidth))
        } else {
            IntelligenceGradient()
                .opacity(0.45)
        }
    }
}

extension TranscriptWindow {
    /// The view draws with the font the cutter measures with.
    static var font: CTFont { NSFont.systemFont(ofSize: 12, weight: .medium) as CTFont }

    /// The production cutter. One typesetter over the text it is given, so every script breaks by its own rules.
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
