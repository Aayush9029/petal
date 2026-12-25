import SwiftUI

/// A white glass capsule that jumps out of the menu bar icon, then draws an arrow back to it.
struct MicrophonePointerView: View {
    static let size = CGSize(width: 280, height: 132)
    private static let arrowHeight: CGFloat = 60
    private static let capsuleHeight: CGFloat = 48
    private static let gap: CGFloat = 5
    private static let hopHeight: CGFloat = 8

    /// The distance from the left edge to the middle of the menu bar icon.
    let tipX: CGFloat
    let action: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isOut = false

    var body: some View {
        VStack(spacing: Self.gap) {
            arrow
                .frame(height: Self.arrowHeight)

            Button(action: action) { capsule }
                .buttonStyle(.plain)
                .help("Allow Petal to use the microphone")
                .keyframeAnimator(initialValue: CGFloat.zero, repeating: !reduceMotion) { content, lift in
                    content.offset(y: -lift)
                } keyframes: { _ in
                    KeyframeTrack {
                        LinearKeyframe(0, duration: 1.7)
                        CubicKeyframe(Self.hopHeight, duration: 0.14)
                        CubicKeyframe(0, duration: 0.16)
                        CubicKeyframe(Self.hopHeight * 0.6, duration: 0.12)
                        SpringKeyframe(0, duration: 0.5, spring: .bouncy)
                    }
                }
                .frame(maxWidth: .infinity)
                .scaleEffect(isOut || reduceMotion ? 1 : 0.1, anchor: iconAnchor)
                .opacity(isOut ? 1 : 0)
                .animation(reduceMotion ? .easeOut(duration: 0.2) : .spring(duration: 0.5, bounce: 0.42), value: isOut)
        }
        .frame(width: Self.size.width, height: Self.size.height, alignment: .top)
        .onAppear { isOut = true }
    }

    /// The icon, as seen from the capsule.
    private var iconAnchor: UnitPoint {
        UnitPoint(x: tipX / Self.size.width, y: -(Self.arrowHeight + Self.gap) / Self.capsuleHeight)
    }

    private var arrow: some View {
        ZStack {
            pen(.black.opacity(0.4), width: 6.5)
            pen(.white, width: 3)
        }
        .accessibilityHidden(true)
    }

    /// Draws the curve and then the head, like a hand would.
    private func pen(_ color: Color, width: CGFloat) -> some View {
        let style = StrokeStyle(lineWidth: width, lineCap: .round, lineJoin: .round)
        let end: CGFloat = isOut ? 1 : 0
        return ZStack {
            PointerArrow(tipX: tipX, part: .curve)
                .trim(from: 0, to: end)
                .stroke(color, style: style)
                .animation(reduceMotion ? nil : .timingCurve(0.5, 0.05, 0.35, 1, duration: 0.6).delay(0.4), value: isOut)
            PointerArrow(tipX: tipX, part: .head)
                .trim(from: 0, to: end)
                .stroke(color, style: style)
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.26).delay(1.08), value: isOut)
        }
    }

    private var capsule: some View {
        HStack(spacing: 10) {
            Image(systemName: "mic.slash.fill")
                .font(.system(size: 14, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 32, height: 32)
                .background(Color.red.gradient, in: .circle)
            VStack(alignment: .leading, spacing: 1) {
                Text("Microphone access needed")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(.black)
                Text("Click to allow")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.black.opacity(0.55))
            }
        }
        .padding(.leading, 8)
        .padding(.trailing, 20)
        .frame(height: Self.capsuleHeight)
        .background {
            Capsule()
                .fill(LinearGradient(colors: [.white, .white.opacity(0.9)], startPoint: .top, endPoint: .bottom))
                .background(.ultraThinMaterial, in: .capsule)
        }
        .overlay { Capsule().strokeBorder(.black.opacity(0.12), lineWidth: 0.5) }
        .contentShape(.capsule)
        .environment(\.colorScheme, .light)
        .accessibilityElement(children: .combine)
    }
}

/// An S from the middle of the capsule to the icon. It keeps its bends when the icon is straight above.
private struct PointerArrow: Shape {
    private static let bend: CGFloat = 30
    private static let headLength: CGFloat = 13
    private static let headAngle = CGFloat.pi / 5

    enum Part {
        case curve
        case head
    }

    let tipX: CGFloat
    let part: Part

    func path(in rect: CGRect) -> Path {
        let start = CGPoint(x: rect.midX, y: rect.maxY - 4)
        let tip = CGPoint(x: tipX, y: rect.minY + 4)
        let side: CGFloat = tip.x < start.x ? -1 : 1
        let reach = (start.y - tip.y) * 0.9
        let arrival = CGPoint(x: tip.x + side * Self.bend, y: tip.y + reach)

        var path = Path()
        if part == .curve {
            path.move(to: start)
            path.addCurve(to: tip, control1: CGPoint(x: start.x - side * Self.bend, y: start.y - reach), control2: arrival)
            return path
        }

        let back = atan2(arrival.y - tip.y, arrival.x - tip.x)
        func barb(_ angle: CGFloat) -> CGPoint {
            CGPoint(x: tip.x + Self.headLength * cos(back + angle), y: tip.y + Self.headLength * sin(back + angle))
        }
        path.move(to: barb(Self.headAngle))
        path.addLine(to: tip)
        path.addLine(to: barb(-Self.headAngle))
        return path
    }
}

#Preview {
    VStack(spacing: 20) {
        MicrophonePointerView(tipX: 140) {}
        MicrophonePointerView(tipX: 240) {}
    }
    .padding()
    .background(.blue.gradient)
}
