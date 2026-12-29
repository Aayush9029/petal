import Foundation
import Testing
@testable import TinyASR

@Test
func tinyASRFeaturesFrameCountAndSubFrameEdgeLengths() throws {
    let features = TinyASRFeatures()

    for n in [0, 1, 79] {
        let out = try features.extract([Float](repeating: 0.1, count: n))
        #expect(out.isEmpty)
        #expect(TinyASRFeatures.frameCount(forSampleCount: n) == 0)
    }

    for n in [80, 81, 159, 160, 239, 240, 279, 280, 399, 400, 401, 480] {
        let expectedFrames = (n + 80) / 160
        var samples = [Float](repeating: 0, count: n)
        for i in 0..<n {
            samples[i] = Float(sin(Double(i) * 0.17))
        }
        let out = try features.extract(samples)
        #expect(TinyASRFeatures.frameCount(forSampleCount: n) == expectedFrames)
        #expect(out.count == expectedFrames * 80)
        #expect(out.allSatisfy { $0.isFinite })
    }
}

@Test
func tinyASRVirtualPaddingMatchesExplicitSilenceAroundASlice() throws {
    let features = TinyASRFeatures()
    let silence = [Float](repeating: 0, count: 12 * TinyASRFeatures.frameShift)
    for count in [1, 79, 401, 2_561, 64_137] {
        let samples = (0..<count).map { Float($0 % 29 - 14) / 16 }
        let source = [Float.nan] + samples + [Float.nan]
        let expected = try features.extract(silence + samples + silence)
        let actual = try features.extract(source[1...count], padding: silence.count)
        #expect(actual.count == expected.count)
        #expect(zip(actual, expected).allSatisfy { abs($0 - $1) < 0.001 })
    }
}

@Test
func tinyASRFeaturesSilenceAndConstantDCRemovalHitLogEpsilonFloor() throws {
    let features = TinyASRFeatures()
    let expectedFloor = logf(Float.ulpOfOne)

    for value: Float in [0.0, 0.75, -0.5] {
        let out = try features.extract([Float](repeating: value, count: 1_600))
        #expect(out.count == 10 * 80)
        for v in out {
            #expect(abs(v - expectedFloor) < 1e-5)
        }
    }
}

@Test
func tinyASRFeaturesMatchesUpstreamRustReferenceGoldenVectors() throws {
    let features = TinyASRFeatures()

    func assertSpotChecks(
        _ out: [Float],
        expectedCount: Int,
        spots: [(frame: Int, bin: Int, expected: Float)],
        expectedSum: Double,
        expectedMin: Float,
        expectedMax: Float,
        tolerance: Float = 2e-3
    ) {
        #expect(out.count == expectedCount)
        for spot in spots {
            let actual = out[spot.frame * 80 + spot.bin]
            #expect(abs(actual - spot.expected) < tolerance)
        }
        let sum = out.reduce(0.0) { $0 + Double($1) }
        #expect(abs(sum - expectedSum) < Double(expectedCount) * 1e-4)
        #expect(abs((out.min() ?? 0) - expectedMin) < tolerance)
        #expect(abs((out.max() ?? 0) - expectedMax) < tolerance)
    }

    // Multi-pass Kaldi reflection across both ends (n = 80 -> 1 frame)
    var prng80 = [Float](repeating: 0, count: 80)
    var seed: UInt64 = 0x9E37_79B9_7F4A_7C15
    for i in 0..<80 {
        seed ^= seed >> 12
        seed ^= seed << 25
        seed ^= seed >> 27
        let r = seed &* 0x2545_F491_4F6C_DD1D
        let u = Float(r >> 40) / Float(1 << 24)
        prng80[i] = u * 2.0 - 1.0
    }
    assertSpotChecks(
        try features.extract(prng80),
        expectedCount: 80,
        spots: [
            (0, 0, -6.691203), (0, 1, -6.952602), (0, 7, -1.993558),
            (0, 19, 0.9942584), (0, 39, 4.19603), (0, 59, 5.27449),
            (0, 78, 8.478476), (0, 79, 6.21563),
        ],
        expectedSum: 229.172354,
        expectedMin: -6.952602,
        expectedMax: 8.770059
    )

    // Left boundary reflection (impulse at sample 0)
    var impulse0 = [Float](repeating: 0, count: 1_600)
    impulse0[0] = 1.0
    assertSpotChecks(
        try features.extract(impulse0),
        expectedCount: 10 * 80,
        spots: [
            (0, 0, -6.951076), (0, 1, -6.210818), (0, 7, -4.292671),
            (0, 19, -2.006285), (0, 39, 0.5158351), (0, 59, 2.071136),
            (0, 78, 0.5160058), (0, 79, -0.053019), (5, 0, -15.942385),
        ],
        expectedSum: -11_505.222818,
        expectedMin: -15.942385,
        expectedMax: 2.216680
    )

    // Right boundary reflection (impulse at final sample)
    var impulseEnd = [Float](repeating: 0, count: 1_600)
    impulseEnd[1_599] = -1.0
    assertSpotChecks(
        try features.extract(impulseEnd),
        expectedCount: 10 * 80,
        spots: [
            (0, 0, -15.942385),
            (9, 0, -6.573), (9, 7, -4.171732), (9, 19, -2.005645),
            (9, 39, 0.4990669), (9, 59, 2.052295), (9, 79, -0.07218474),
        ],
        expectedSum: -11_503.142685,
        expectedMin: -15.942385,
        expectedMax: 2.197652
    )

    // Multi-tone spectral accuracy (220 Hz, 1350 Hz, 4800 Hz, 7400 Hz)
    var multisine = [Float](repeating: 0, count: 16_000)
    for i in 0..<16_000 {
        let t = Double(i) / 16_000.0
        let v =
            0.4 * sin(2.0 * .pi * 220.0 * t)
            + 0.3 * sin(2.0 * .pi * 1350.0 * t)
            + 0.2 * sin(2.0 * .pi * 4800.0 * t)
            + 0.1 * cos(2.0 * .pi * 7400.0 * t)
        multisine[i] = Float(v)
    }
    assertSpotChecks(
        try features.extract(multisine),
        expectedCount: 100 * 80,
        spots: [
            (0, 0, -3.566492), (0, 7, 1.8656), (0, 79, 6.376593),
            (50, 0, -7.728579), (50, 7, 2.603825), (50, 39, -8.134509), (50, 79, 6.452894),
            (99, 0, -3.105104), (99, 7, 1.748729), (99, 79, 6.354691),
        ],
        expectedSum: -62_503.259020,
        expectedMin: -15.857392,
        expectedMax: 7.231168
    )

    // Large DC offset with weak AC tone (verifies DC subtraction precedes pre-emphasis)
    var dcPlusSine = [Float](repeating: 0, count: 3_200)
    for i in 0..<3_200 {
        let t = Double(i) / 16_000.0
        dcPlusSine[i] = Float(0.85 + 0.001 * sin(2.0 * .pi * 440.0 * t))
    }
    assertSpotChecks(
        try features.extract(dcPlusSine),
        expectedCount: 20 * 80,
        spots: [
            (0, 7, -13.94673), (0, 19, -12.1773),
            (19, 7, -13.81371), (19, 19, -12.1724),
        ],
        expectedSum: -24_738.254074,
        expectedMin: -15.942385,
        expectedMax: -8.082647
    )

    // Parallel-path speech-like regression (1319 frames = full_t656 CoreML bucket)
    var speech = [Float](repeating: 0, count: 211_040)
    var lcg: UInt64 = 0x1234_5678_9ABC_DEF0
    for i in 0..<211_040 {
        let t = Double(i) / 16_000.0
        let env = pow(0.5 + 0.5 * sin(2.0 * .pi * 2.3 * t), 2.0)
        let f0 = 130.0 + 35.0 * sin(2.0 * .pi * 0.7 * t)
        var sig = 0.0
        for h in 1...12 {
            sig += sin(2.0 * .pi * Double(h) * f0 * t) / Double(h)
        }
        lcg = lcg &* 6364136223846793005 &+ 1442695040888963407
        let noise = (Double(lcg >> 40) / Double(1 << 24) * 2.0 - 1.0) * 0.02
        speech[i] = Float(env * (0.25 * sig + noise))
    }
    assertSpotChecks(
        try features.extract(speech),
        expectedCount: 1_319 * 80,
        spots: [
            (0, 0, -5.336178), (0, 19, -3.305206), (0, 79, -4.130617),
            (659, 0, -11.21251), (659, 19, 2.868822), (659, 79, 2.145368),
            (1_318, 0, -6.934752), (1_318, 39, 2.082263), (1_318, 79, -0.9625411),
        ],
        expectedSum: -645_050.247392,
        expectedMin: -15.942385,
        expectedMax: 6.113120
    )
}

@Test
func tinyASRFeaturesAmplitudeScalingMatchesUnscaledPowerLog() throws {
    let features = TinyASRFeatures()
    let base = (0..<3_200).map { i in
        Float(0.2 * sin(2.0 * .pi * 1_000.0 * Double(i) / 16_000.0))
    }
    let doubled = base.map { $0 * 2.0 }

    let m1 = try features.extract(base)
    let m2 = try features.extract(doubled)
    let expectedShift = logf(4.0)
    var checkedActiveBins = 0
    for i in 0..<m1.count where m1[i] > -10.0 {
        #expect(abs((m2[i] - m1[i]) - expectedShift) < 1e-4)
        checkedActiveBins += 1
    }
    #expect(checkedActiveBins > 50)
}

@Test
func tinyASRFeaturesIsDeterministicAcrossConcurrentCalls() async throws {
    let features = TinyASRFeatures()
    let samples = (0..<64_000).map { i in
        Float(0.3 * sin(2.0 * .pi * 330.0 * Double(i) / 16_000.0) + 0.15 * cos(2.0 * .pi * 2_400.0 * Double(i) / 16_000.0))
    }
    let reference = try features.extract(samples)
    #expect(reference.count == 400 * 80)

    try await withThrowingTaskGroup(of: [Float].self) { group in
        for _ in 0..<8 {
            group.addTask {
                try features.extract(samples)
            }
        }
        for try await result in group {
            #expect(result == reference)
        }
    }
}

@Test
func tinyASRFeaturesRejectsNonFiniteAudio() {
    let features = TinyASRFeatures()

    for bad: Float in [.nan, .infinity, -.infinity] {
        #expect(throws: TinyASRError.invalidAudio) {
            _ = try features.extract([0.0, bad, 0.0])
        }

        var interior = [Float](repeating: 0.1, count: 40_000)
        interior[20_123] = bad
        #expect(throws: TinyASRError.invalidAudio) {
            _ = try features.extract(interior)
        }

        var boundary = [Float](repeating: 0.1, count: 1_600)
        boundary[0] = bad
        #expect(throws: TinyASRError.invalidAudio) {
            _ = try features.extract(boundary)
        }
    }
}
