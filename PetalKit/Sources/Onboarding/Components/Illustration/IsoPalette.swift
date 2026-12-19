import SwiftUI

/// The tones of a drawing. The top is the lightest face in both appearances.
struct IsoPalette {
    var top: Color
    var left: Color
    var right: Color
    var edge: Color
    var etch: Color
    var accent: Color
    var accentTop: Color
    var accentLeft: Color
    var accentRight: Color
    var sheen: [Color]

    static let light = IsoPalette(
        top: Color(hex: 0xFFFFFF), left: Color(hex: 0xEFEFF1), right: Color(hex: 0xE1E1E4),
        edge: Color(hex: 0x8A8A90), etch: Color(hex: 0xB9B9BE), accent: Color(hex: 0x1C1C1E),
        accentTop: Color(hex: 0xDADADD), accentLeft: Color(hex: 0xB9B9BE), accentRight: Color(hex: 0x9C9CA2),
        sheen: [Color(hex: 0xFFFFFF), Color(hex: 0xF0F0F3)]
    )

    static let dark = IsoPalette(
        top: Color(hex: 0x6E6E75), left: Color(hex: 0x55555B), right: Color(hex: 0x434348),
        edge: Color(hex: 0xD6D6DC), etch: Color(hex: 0xA2A2A9), accent: Color(hex: 0xFFFFFF),
        accentTop: Color(hex: 0xF2F2F5), accentLeft: Color(hex: 0xC6C6CC), accentRight: Color(hex: 0xA4A4AA),
        sheen: [Color(hex: 0x80808A), Color(hex: 0x66666D)]
    )

    /// The detail on a tinted part keeps one dark colour, because a tint is light in both appearances.
    static let mark = Color(hex: 0x3B2A4D)
}

/// A soft gradient for a part that processes the text.
struct IsoTint {
    var top: [Color]
    var left: [Color]
    var right: [Color]

    static let petal = IsoTint(
        top: [Color(hex: 0xFFE3EE), Color(hex: 0xF1DBFF)],
        left: [Color(hex: 0xFFB7D3), Color(hex: 0xDDB4FA)],
        right: [Color(hex: 0xF394BE), Color(hex: 0xC295EE)]
    )

    static let intelligence = IsoTint(
        top: [Color(hex: 0xFFE9D6), Color(hex: 0xFFDDEB), Color(hex: 0xE9E0FF), Color(hex: 0xD9ECFF)],
        left: [Color(hex: 0xFFC29A), Color(hex: 0xFF9EC4)],
        right: [Color(hex: 0xC9A8FF), Color(hex: 0x8FC4FF)]
    )

    static let cloud = IsoTint(
        top: [Color(hex: 0xF1F9FF), Color(hex: 0xD9EEFF)],
        left: [Color(hex: 0xCDE8FF), Color(hex: 0x96CCFF)],
        right: [Color(hex: 0xA9D6FF), Color(hex: 0x74B6F5)]
    )
}

private extension Color {
    init(hex: UInt32) {
        self.init(
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255
        )
    }
}
