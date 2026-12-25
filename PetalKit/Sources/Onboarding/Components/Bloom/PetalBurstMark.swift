import SwiftUI

/// The bare app mark. When the pointer enters it, the welcome effect plays one time across `page`.
public struct PetalBurstMark: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @State private var model = PetalBurstModel()

    private let side: Double
    private let page: CGRect
    private let textArea: CGRect

    /// `page` and `textArea`, where the pattern stays quiet, are relative to the center of the mark.
    public init(side: Double, page: CGRect, textArea: CGRect) {
        self.side = side
        self.page = page
        self.textArea = textArea
    }

    public var body: some View {
        Color.clear
            .frame(width: side, height: side)
            .contentShape(.rect)
            .onHover { isInside in
                if isInside, !reduceMotion {
                    model.pointerEntered()
                } else {
                    model.pointerExited()
                }
            }
            .background {
                TimelineView(.animation(paused: !isPlaying)) { timeline in
                    PetalBurstFrame(
                        time: isPlaying ? model.elapsed(at: timeline.date) : PetalBloomPainter.settled,
                        side: side,
                        ink: PetalBloomPainter.ink(for: colorScheme),
                        page: page,
                        textArea: textArea
                    )
                }
                .allowsHitTesting(false)
            }
            .task(id: model.start) { await model.play() }
            .accessibilityHidden(true)
    }

    private var isPlaying: Bool { model.start != nil && !reduceMotion }
}
