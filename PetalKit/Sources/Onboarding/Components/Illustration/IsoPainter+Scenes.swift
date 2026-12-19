import SwiftUI

extension IsoPainter {
    private static let resultAt = 128.0
    private static let cube = IsoBox(x: 86, y: 30, w: 22, d: 24, h: 16, r: 4)
    private static let disk = IsoBox.cylinder(x: 97, y: 42, z: 0, radius: 13, h: 12)
    private static let cloud = IsoBox(x: 70, y: 38, z: 36, w: 48, d: 9, h: 30)
    private static let microphone: [IsoBox] = [
        .cylinder(x: 34, y: 42, z: 0, radius: 20, h: 4),
        .cylinder(x: 34, y: 42, z: 4, radius: 3.5, h: 22),
        .cylinder(x: 34, y: 42, z: 26, radius: 9, h: 4),
        .cylinder(x: 34, y: 42, z: 30, radius: 15, h: 36),
        .cylinder(x: 34, y: 42, z: 66, radius: 12.5, h: 4),
        .cylinder(x: 34, y: 42, z: 70, radius: 8, h: 3),
    ]
    private static let panel = IsoBox(x: 0, y: 30, w: 132, d: 6, h: 84)
    private static let chip = IsoBox(x: 74, y: 70, z: 14, w: 50, d: 5, h: 15)

    /// The boxes a scene can reach, for the frame.
    static func bounds(of scene: OnboardingScene) -> [IsoBox] {
        var first = sheet
        var second = sheet
        switch scene {
        case .history:
            second.x = 78
            return [first, second]
        case .cleanupOff, .cleanupPetalW1, .cleanupAppleIntelligence:
            second.x = resultAt
            return [first, second, cube]
        case .cleanupCloud:
            second.x = resultAt
            return [first, second, cloud.raised(by: 4)]
        case .microphone:
            first.x = 78
            return microphone + [first]
        case .accessibility:
            return [panel, chip]
        }
    }

    func draw(_ scene: OnboardingScene, in context: inout GraphicsContext) {
        switch scene {
        case let .history(transcript, audio):
            sheet(at: 0, text: .written(Self.longLines), isGhost: !transcript, in: &context)
            waveform(at: 78, isGhost: !audio, in: &context)

        case .cleanupOff:
            sheet(at: 0, text: .raw, in: &context)
            flow(from: 68, to: Self.resultAt - 6, in: &context)
            sheet(at: Self.resultAt, text: .raw, in: &context)

        case .cleanupPetalW1:
            sheet(at: 0, text: .raw, in: &context)
            flow(from: 68, to: 84, in: &context)
            flow(from: 110, to: Self.resultAt - 6, in: &context)
            petalCube(in: &context)
            sheet(at: Self.resultAt, y: 22, depth: 40, text: .written(Self.shortLines), in: &context)

        case .cleanupAppleIntelligence:
            sheet(at: 0, text: .raw, in: &context)
            flow(from: 68, to: 84, in: &context)
            flow(from: 110, to: Self.resultAt - 6, in: &context)
            intelligenceDisk(in: &context)
            sheet(at: Self.resultAt, text: .written(Self.longLines), in: &context)

        case .cleanupCloud:
            let up: [(Double, Double, Double)] = [(62, 42, 4), (84, 42, 4), (84, 42, 38)]
            let down: [(Double, Double, Double)] = [(106, 42, 38), (106, 42, 4), (Self.resultAt, 42, 4)]
            sheet(at: 0, text: .raw, in: &context)
            stroke(path(up), palette.edge, dashes: true, in: &context)
            stroke(path(down), palette.edge, dashes: true, in: &context)
            traveller(along: up + down, seconds: 3.2, in: &context)
            cloud(Self.cloud.raised(by: bob), in: &context)
            sheet(at: Self.resultAt, text: .written(Self.longLines), in: &context)

        case .microphone:
            stroke(path([(54, 42, 0), (78, 42, 0)]), palette.edge, dashes: true, in: &context)
            for (index, part) in Self.microphone.enumerated() {
                solid(part, frontEdge: false, in: &context)
                guard index == 3 else { continue }
                for z in [39.0, 48, 57] {
                    let arc = (0 ... 16).map { step -> (Double, Double, Double) in
                        let angle = -Double.pi / 4 + Double(step) / 16 * .pi
                        return (34 + 15 * cos(angle), 42 + 15 * sin(angle), z)
                    }
                    stroke(path(arc), palette.edge, in: &context)
                }
            }
            waveform(at: 78, in: &context)

        case .accessibility:
            window(in: &context)
        }
    }

    private func petalCube(in context: inout GraphicsContext) {
        let cube = Self.cube.raised(by: bob)
        solid(cube, .tint(.petal), in: &context)
        let z = cube.z + cube.h
        var dots = Path()
        for (column, row) in [(0, 1), (1, 0), (1, 1), (1, 2), (2, 0), (2, 1), (2, 2), (3, 1)] {
            let x = cube.x + 3.5 + Double(column) * 4
            let y = cube.y + 6 + Double(row) * 4.5
            dots.addPath(path([(x, y, z), (x + 2.6, y, z), (x + 2.6, y + 2.6, z), (x, y + 2.6, z)]).closed)
        }
        context.fill(dots, with: .color(IsoPalette.mark))
    }

    private func intelligenceDisk(in context: inout GraphicsContext) {
        let disk = Self.disk.raised(by: bob)
        solid(disk, .tint(.intelligence), frontEdge: false, in: &context)
        for radius in [7.0, 2.5] {
            let ring = (0 ... 32).map { step -> (Double, Double, Double) in
                let angle = Double(step) / 32 * 2 * .pi
                return (97 + radius * cos(angle), 42 + radius * sin(angle), disk.z + disk.h)
            }
            context.stroke(path(ring), with: .color(IsoPalette.mark), style: line)
        }
    }

    /// A cloud that stands upright: its outline faces +y and it is `d` thick.
    private func cloud(_ box: IsoBox, in context: inout GraphicsContext) {
        let bumps: [(Double, Double, Double)] = [(8, 8, 8), (21, 13, 12), (34, 8, 8)]
        let sx = box.w / 42
        let sz = box.h / 25
        func top(_ u: Double) -> Double {
            bumps.map { abs(u - $0.0) <= $0.2 ? $0.1 + ($0.2 * $0.2 - (u - $0.0) * (u - $0.0)).squareRoot() : 0 }.max() ?? 0
        }
        func bottom(_ u: Double) -> Double {
            if u < 8 { return 8 - (64 - (u - 8) * (u - 8)).squareRoot() }
            if u > 34 { return 8 - (64 - (u - 34) * (u - 34)).squareRoot() }
            return 0
        }
        let steps = (0 ... 42).map(Double.init)
        let outline = steps.map { ($0 * sx, bottom($0) * sz) } + steps.reversed().map { ($0 * sx, top($0) * sz) }
        let front = outline.map { projection.point(box.x + $0.0, box.y + box.d, box.z + $0.1) }
        let back = outline.map { projection.point(box.x + $0.0, box.y, box.z + $0.1) }
        var band = Path()
        for index in outline.indices {
            let next = (index + 1) % outline.count
            guard outline[next].1 - outline[index].1 - (outline[next].0 - outline[index].0) > 1e-6 else { continue }
            band.addLines([back[index], back[next], front[next], front[index]])
            band.closeSubpath()
        }
        var face = Path()
        face.addLines(front)
        face.closeSubpath()
        context.fill(band, with: .color(IsoTint.cloud.left[1]))
        context.fill(face, with: gradient(IsoTint.cloud.top + [IsoTint.cloud.left[1]], over: face, vertical: true))
        context.stroke(face, with: .color(palette.edge), style: line)
    }

    private func window(in context: inout GraphicsContext) {
        let panel = Self.panel
        let face = panel.y + panel.d
        solid(panel, in: &context)
        stroke(path([(0, face, 70), (panel.w, face, 70)]), palette.edge, in: &context)
        for x in [9.0, 17, 25] {
            let ring = (0 ... 16).map { step -> (Double, Double, Double) in
                let angle = Double(step) / 16 * 2 * .pi
                return (x + 2.4 * cos(angle), face, 77 + 2.4 * sin(angle))
            }
            stroke(path(ring), palette.edge, in: &context)
        }
        for (z, end) in [(56.0, 112.0), (44, 122), (32, 70)] {
            stroke(path([(12, face, z), (end, face, z)]), palette.edge, in: &context)
        }
        let cursorIsOn = time == 0 || time.truncatingRemainder(dividingBy: 1.1) < 0.55
        if cursorIsOn {
            stroke(path([(76, face, 26), (76, face, 38)]), palette.accent, in: &context)
        }
        stroke(path([(82, 36, 21), (82, 70, 21)]), palette.edge, dashes: true, in: &context)

        let phase = time.truncatingRemainder(dividingBy: 3.2) / 3.2
        let travel = time > 0 ? min(max((phase - 0.15) / 0.4, 0), 1) : 0
        let eased = travel * travel * (3 - 2 * travel)
        var chip = Self.chip
        chip.y -= 26 * eased
        chip.z += 8 * eased
        solid(chip, .accent, in: &context)
        let chipFace = chip.y + chip.d
        stroke(path([(chip.x + 8, chipFace, chip.z + 7.5), (chip.x + 40, chipFace, chip.z + 7.5)]), palette.accent, in: &context)
    }
}

private extension Path {
    var closed: Path {
        var path = self
        path.closeSubpath()
        return path
    }
}
