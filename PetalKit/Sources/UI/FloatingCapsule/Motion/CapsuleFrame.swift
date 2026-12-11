import CoreGraphics

struct CapsuleFrame: Equatable, Sendable {
    var pill: Blob
    /// Points of glass above the pill's row.
    var loft: CGFloat = 0
    var secondary: Blob
    var contentOpacity: Double
    var contentBlur: Double
    var secondaryOpacity: Double
    var secondaryBlur: Double
    /// The words in the loft. They leave with the pill's content, and on their own when only the loft closes.
    var loftOpacity: Double = 1
    var loftBlur: Double = 0
    var ripple: Ripple?
    var glow: SIMD3<Double>
    var visibility: Double
    var diffusion: Double = 0
    var glassBlur: Double = 0
    var isDismissing = false
    var stopHover: Double = 0
    var transcribeHover: Double = 0
    var danger: Double = 0
    var burstAge: Double?
    var isSplit: Bool
    var isVisible: Bool

    struct Blob: Equatable, Sendable {
        var center: CGPoint
        var size: CGSize

        static let zero = Blob(center: .zero, size: .zero)

        var rect: CGRect {
            CGRect(
                x: center.x - size.width / 2,
                y: center.y - size.height / 2,
                width: size.width,
                height: size.height
            )
        }
    }

    struct Ripple: Equatable, Sendable {
        var center: CGPoint
        var halfSize: CGSize
        var age: Double
        var strength: Double
        /// Glass above the row that sent the ripple. `center` and `halfSize` stay the row's.
        var loft: CGFloat = 0
    }

    /// The glass outline: the row plus the loft above it.
    var body: Blob {
        Blob(
            center: CGPoint(x: pill.center.x, y: pill.center.y - loft / 2),
            size: CGSize(width: pill.size.width, height: pill.size.height + loft)
        )
    }

    var loftBlob: Blob {
        Blob(
            center: CGPoint(x: pill.center.x, y: pill.center.y - pill.size.height / 2 - loft / 2),
            size: CGSize(width: pill.size.width, height: loft)
        )
    }

    var rippleOnly: CapsuleFrame {
        var frame = self
        frame.visibility = 0
        return frame
    }

    static let hidden = CapsuleFrame(
        pill: .zero,
        secondary: .zero,
        contentOpacity: 0,
        contentBlur: 0,
        secondaryOpacity: 0,
        secondaryBlur: 0,
        ripple: nil,
        glow: .zero,
        visibility: 0,
        isSplit: false,
        isVisible: false
    )
}

struct CapsuleLight: Equatable, Sendable {
    var time: Double = 0
    var level: Double = 0
    var strength: Double = 1
    var orbitTurns: Double = 0
    var orbitStrength: Double = 0
    var orbitIsStill = false
}
