import SwiftUI

struct LiveWaveform: View {
    private let level: Double
    private let bars: Int
    private let rows: Int
    private let tint: Color
    private let metrics: WaveformMetrics
    private let gain: Double
    private let responseExponent: Double
    private let sampleInterval: Duration

    @State private var model: LiveWaveformModel

    init(
        level: Double,
        bars: Int,
        rows: Int,
        tint: Color,
        metrics: WaveformMetrics,
        gain: Double,
        responseExponent: Double,
        sampleInterval: Duration
    ) {
        self.level = level
        self.bars = bars
        self.rows = rows
        self.tint = tint
        self.metrics = metrics
        self.gain = gain
        self.responseExponent = responseExponent
        self.sampleInterval = sampleInterval
        _model = State(initialValue: LiveWaveformModel(sampleCount: bars))
    }

    var body: some View {
        Canvas { context, size in
            WaveformCanvasRenderer.draw(
                values: Array(model.samples.suffix(bars)),
                rows: rows,
                tint: tint,
                metrics: metrics,
                in: context,
                size: size
            )
        }
        .frame(width: metrics.width(bars: bars), height: metrics.height(rows: rows))
        .onChange(of: level, initial: true) { _, newLevel in
            let clamped = min(max(newLevel, 0), 1)
            model.updateLevel(pow(clamped, responseExponent) * gain)
        }
        .onChange(of: bars) { _, bars in
            model.padHistory(to: bars)
        }
        .task {
            await model.run(sampleInterval: sampleInterval)
        }
        .accessibilityLabel("Input level")
        .accessibilityValue(level < 0.08 ? "Quiet" : "Active")
    }
}
