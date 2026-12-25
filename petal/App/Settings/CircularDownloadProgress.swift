import SwiftUI

struct CircularDownloadProgress: View {
    let fraction: Double
    var size: CGFloat = 18
    var lineWidth: CGFloat = 3.5

    var body: some View {
        ZStack {
            Circle().stroke(.secondary.opacity(0.24), lineWidth: lineWidth)
            Circle()
                .trim(from: 0, to: max(0.03, min(1, fraction)))
                .stroke(.primary, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                .rotationEffect(.degrees(-90))
        }
        .frame(width: size, height: size)
        .animation(.linear(duration: 0.15), value: fraction)
    }
}

#Preview {
    HStack {
        CircularDownloadProgress(fraction: 0)
        CircularDownloadProgress(fraction: 0.4)
        CircularDownloadProgress(fraction: 1)
    }
    .padding()
}
