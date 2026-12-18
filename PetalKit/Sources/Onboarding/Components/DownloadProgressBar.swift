import SwiftUI

struct DownloadProgressBar: View {
    let fraction: Double
    var isPaused = false

    var body: some View {
        Capsule()
            .fill(.quaternary)
            .frame(height: 6)
            .overlay(alignment: .leading) {
                GeometryReader { proxy in
                    Capsule()
                        .fill(isPaused ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary))
                        .frame(width: max(6, proxy.size.width * min(max(fraction, 0), 1)))
                }
            }
            .animation(.smooth(duration: 0.3), value: fraction)
            .accessibilityElement()
            .accessibilityLabel("Download progress")
            .accessibilityValue("\(Int((fraction * 100).rounded())) percent")
    }
}

#Preview {
    VStack(spacing: 16) {
        DownloadProgressBar(fraction: 0.42)
        DownloadProgressBar(fraction: 0.42, isPaused: true)
    }
    .padding()
    .frame(width: 400)
}
