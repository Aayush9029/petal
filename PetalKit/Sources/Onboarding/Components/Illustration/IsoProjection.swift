import CoreGraphics

struct IsoProjection {
    var scale: Double = 1
    var origin: CGPoint = .zero

    func point(_ x: Double, _ y: Double, _ z: Double = 0) -> CGPoint {
        CGPoint(x: origin.x + (x - y) * 0.8660254 * scale, y: origin.y + ((x + y) / 2 - z) * scale)
    }

    static func fitting(_ boxes: [IsoBox], in size: CGSize, padding: Double = 4) -> IsoProjection {
        let unit = IsoProjection()
        var bounds = CGRect.null
        for box in boxes {
            for x in [box.x, box.x + box.w] {
                for y in [box.y, box.y + box.d] {
                    for z in [box.z, box.z + box.h] {
                        bounds = bounds.union(CGRect(origin: unit.point(x, y, z), size: .zero))
                    }
                }
            }
        }
        guard bounds.width > 0, bounds.height > 0 else { return unit }
        let scale = min((size.width - 2 * padding) / bounds.width, (size.height - 2 * padding) / bounds.height)
        return IsoProjection(
            scale: scale,
            origin: CGPoint(x: size.width / 2 - bounds.midX * scale, y: size.height / 2 - bounds.midY * scale)
        )
    }
}
