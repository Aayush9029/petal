import Foundation

/// A box in world units: x runs to the lower right on screen, y to the lower left, z up.
struct IsoBox {
    var x: Double
    var y: Double
    var z: Double = 0
    var w: Double
    var d: Double
    var h: Double
    var r: Double = 0

    static func cylinder(x: Double, y: Double, z: Double, radius: Double, h: Double) -> IsoBox {
        IsoBox(x: x - radius, y: y - radius, z: z, w: 2 * radius, d: 2 * radius, h: h, r: radius)
    }

    var depth: Double { (x + w / 2 + y + d / 2) * 1000 + z }

    func raised(by lift: Double) -> IsoBox {
        var box = self
        box.z += lift
        return box
    }
}
