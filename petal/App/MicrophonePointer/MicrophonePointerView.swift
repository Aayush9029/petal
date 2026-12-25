import SwiftUI
import UI

/// An arrow from a glass label up to the menu bar icon.
struct MicrophonePointerView: View {
    static let size = CGSize(width: 250, height: 104)
    private static let arrowHeight: CGFloat = 50

    /// The distance from the left edge to the middle of the menu bar icon.
    let tipX: CGFloat
    let action: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isDrawn = false

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                arrow.stroke(.black.opacity(0.45), style: StrokeStyle(lineWidth: 6, lineCap: .round, lineJoin: .round))
                arrow.stroke(.white, style: StrokeStyle(lineWidth: 2.5, lineCap: .round, lineJoin: .round))
            }
            .frame(height: Self.arrowHeight)

            Button(action: action) {
                FutureCapsuleSwatch {
                    Label("Microphone access needed", systemImage: "mic.slash.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 18)
                        .frame(height: 42)
                }
                .contentShape(.capsule)
            }
            .buttonStyle(.plain)
            .help("Allow Petal to use the microphone")
        }
        .frame(width: Self.size.width, height: Self.size.height, alignment: .top)
        .onAppear {
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.5).delay(0.1)) { isDrawn = true }
        }
    }

    private var arrow: some Shape {
        PointerArrow(tipX: tipX).trim(from: 0, to: isDrawn ? 1 : 0)
    }
}

private struct PointerArrow: Shape {
    let tipX: CGFloat

    func path(in rect: CGRect) -> Path {
        let tip = CGPoint(x: tipX, y: rect.minY + 6)
        let start = CGPoint(x: min(tipX + 46, rect.maxX - 30), y: rect.maxY - 4)
        var path = Path()
        path.move(to: start)
        path.addQuadCurve(to: tip, control: CGPoint(x: tipX + 2, y: rect.maxY - 6))
        path.move(to: CGPoint(x: tip.x - 8, y: tip.y + 10))
        path.addLine(to: tip)
        path.addLine(to: CGPoint(x: tip.x + 9, y: tip.y + 9))
        return path
    }
}

#Preview {
    MicrophonePointerView(tipX: 125) {}
        .padding()
        .background(.blue.gradient)
}
