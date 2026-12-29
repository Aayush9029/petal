import Darwin
import Dispatch
import Foundation
import simd

// Tables are immutable after initialization. Parallel extraction uses disjoint output and per-worker scratch.
final class TinyASRFeatures: @unchecked Sendable {
    static let sampleRate = 16_000
    static let melBinCount = 80
    static let frameLength = 400
    static let frameShift = 160
    static let fftSize = 512

    private static let halfFFT = fftSize / 2
    private static let halfFrame = frameLength / 2
    private static let parallelFrameThreshold = 160
    private static let minFramesPerChunk = 48

    private let floatBacking: UnsafeMutablePointer<Float>
    private let intBacking: UnsafeMutablePointer<Int32>
    private let winE: UnsafePointer<Float>
    private let winO: UnsafePointer<Float>
    private let twRadix4: UnsafePointer<Float>
    private let twUnpack: UnsafePointer<Float>
    private let wRise: UnsafePointer<Float>
    private let wFall: UnsafePointer<Float>
    private let digitRev4: UnsafePointer<Int32>
    private let intervalStart: UnsafePointer<Int32>
    private let parallelWorkers: Int

    init() {
        let totalFloats = 200 + 200 + 756 + 384 + 256 + 256
        let totalInts = 256 + 82
        let fb = UnsafeMutablePointer<Float>.allocate(capacity: totalFloats)
        let ib = UnsafeMutablePointer<Int32>.allocate(capacity: totalInts)

        let winE = fb
        let winO = fb + 200
        let twRadix4 = fb + 400
        let twUnpack = fb + 1156
        let wRise = fb + 1540
        let wFall = fb + 1796

        let digitRev4 = ib
        let intervalStart = ib + 256

        for k in 0..<Self.halfFrame {
            let e = Float(pow(0.5 - 0.5 * cos(2.0 * Double.pi * Double(2 * k) / 399.0), 0.85))
            let o = Float(pow(0.5 - 0.5 * cos(2.0 * Double.pi * Double(2 * k + 1) / 399.0), 0.85))
            winE[k] = e
            winO[k] = o
        }

        for i in 0..<Self.halfFFT {
            let d0 = i & 3
            let d1 = (i >> 2) & 3
            let d2 = (i >> 4) & 3
            let d3 = (i >> 6) & 3
            digitRev4[i] = Int32((d0 << 6) | (d1 << 4) | (d2 << 2) | d3)
        }

        // Pre-negated sin avoids Swift's SIMD unary negation emitting `0.0 - v` before FMLA.
        var off = 0
        for m in [4, 16, 64] {
            let n4 = 4 * m
            for j in 0..<m {
                let a1 = -2.0 * Double.pi * Double(j) / Double(n4)
                let a2 = -2.0 * Double.pi * Double(2 * j) / Double(n4)
                let a3 = -2.0 * Double.pi * Double(3 * j) / Double(n4)
                let s1 = Float(sin(a1))
                let s2 = Float(sin(a2))
                let s3 = Float(sin(a3))
                twRadix4[off + 0] = Float(cos(a1))
                twRadix4[off + 1] = s1
                twRadix4[off + 2] = -s1
                twRadix4[off + 3] = Float(cos(a2))
                twRadix4[off + 4] = s2
                twRadix4[off + 5] = -s2
                twRadix4[off + 6] = Float(cos(a3))
                twRadix4[off + 7] = s3
                twRadix4[off + 8] = -s3
                off += 9
            }
        }

        for k in 0..<128 {
            let a = -2.0 * Double.pi * Double(k) / Double(Self.fftSize)
            let s = Float(sin(a))
            twUnpack[3 * k + 0] = Float(cos(a))
            twUnpack[3 * k + 1] = s
            twUnpack[3 * k + 2] = -s
        }

        for i in 0..<Self.halfFFT {
            wRise[i] = 0
            wFall[i] = 0
        }
        let lo = Self.melScale(20.0)
        let hi = Self.melScale(7600.0)
        let delta = (hi - lo) / Double(Self.melBinCount + 1)
        var curBin = 0
        while curBin < Self.halfFFT && Self.melScale(Double(curBin) * 16_000.0 / 512.0) <= lo {
            curBin += 1
        }
        for q in 0..<(Self.melBinCount + 1) {
            intervalStart[q] = Int32(curBin)
            let mLo = lo + Double(q) * delta
            let mHi = lo + Double(q + 1) * delta
            while curBin < Self.halfFFT {
                let m = Self.melScale(Double(curBin) * 16_000.0 / 512.0)
                let inside = (q == Self.melBinCount) ? (m < mHi) : (m <= mHi)
                if !inside { break }
                wRise[curBin] = Float((m - mLo) / (mHi - mLo))
                wFall[curBin] = Float((mHi - m) / (mHi - mLo))
                curBin += 1
            }
        }
        intervalStart[Self.melBinCount + 1] = Int32(curBin)

        self.floatBacking = fb
        self.intBacking = ib
        self.winE = UnsafePointer(winE)
        self.winO = UnsafePointer(winO)
        self.twRadix4 = UnsafePointer(twRadix4)
        self.twUnpack = UnsafePointer(twUnpack)
        self.wRise = UnsafePointer(wRise)
        self.wFall = UnsafePointer(wFall)
        self.digitRev4 = UnsafePointer(digitRev4)
        self.intervalStart = UnsafePointer(intervalStart)
        self.parallelWorkers = Self.detectPerformanceCoreCount()
    }

    deinit {
        floatBacking.deallocate()
        intBacking.deallocate()
    }

    static func frameCount(forSampleCount sampleCount: Int) -> Int {
        guard sampleCount > 0 else { return 0 }
        return (sampleCount + frameShift / 2) / frameShift
    }

    func extract(_ samples: [Float]) throws -> [Float] {
        try extract(samples[...], padding: 0)
    }

    func extract(_ samples: ArraySlice<Float>, padding: Int) throws -> [Float] {
        guard !samples.isEmpty else { return [] }
        let n = samples.count
        let nf = Self.frameCount(forSampleCount: n + 2 * padding)
        if nf == 0 {
            for s in samples where !s.isFinite {
                throw TinyASRError.invalidAudio
            }
            return []
        }

        var hadNonFinite = false
        let output = [Float](unsafeUninitializedCapacity: nf * Self.melBinCount) { buf, initializedCount in
            samples.withUnsafeBufferPointer { sBuf in
                guard let sPtr = sBuf.baseAddress, let outPtr = buf.baseAddress else { return }
                if parallelWorkers <= 1 || nf < Self.parallelFrameThreshold {
                    hadNonFinite = !processRange(sPtr: sPtr, sampleCount: n, padding: padding, outPtr: outPtr, frameLo: 0, frameHi: nf)
                } else {
                    let rawChunk = (nf + parallelWorkers - 1) / parallelWorkers
                    let chunkFrames = max(Self.minFramesPerChunk, (rawChunk + 3) & ~3)
                    let numChunks = (nf + chunkFrames - 1) / chunkFrames
                    // concurrentPerform joins before returning. Each worker owns disjoint output frames and one flag.
                    nonisolated(unsafe) let input = sPtr
                    nonisolated(unsafe) let result = outPtr
                    nonisolated(unsafe) let flags = UnsafeMutablePointer<UInt8>.allocate(capacity: numChunks)
                    defer { flags.deallocate() }
                    DispatchQueue.concurrentPerform(iterations: numChunks) { c in
                        let lo = c * chunkFrames
                        let hi = min(nf, lo + chunkFrames)
                        let ok = self.processRange(
                            sPtr: input,
                            sampleCount: n,
                            padding: padding,
                            outPtr: result,
                            frameLo: lo,
                            frameHi: hi
                        )
                        flags[c] = ok ? 0 : 1
                    }
                    for c in 0..<numChunks where flags[c] != 0 {
                        hadNonFinite = true
                        break
                    }
                }
            }
            initializedCount = hadNonFinite ? 0 : nf * Self.melBinCount
        }

        if hadNonFinite {
            throw TinyASRError.invalidAudio
        }
        return output
    }

    // Limit concurrency to the performance core count on asymmetric CPUs.
    private static func detectPerformanceCoreCount() -> Int {
        var count: Int32 = 0
        var size = MemoryLayout<Int32>.size
        if sysctlbyname("hw.perflevel0.physicalcpu", &count, &size, nil, 0) == 0, count > 0 {
            return min(Int(count), 12)
        }
        return min(max(1, ProcessInfo.processInfo.activeProcessorCount), 8)
    }

    @inline(__always)
    private static func melScale(_ f: Double) -> Double {
        1127.0 * log(1.0 + f / 700.0)
    }

    @inline(__always)
    private static func reflectIndex(_ idx: Int, _ n: Int) -> Int {
        var s = idx
        while s < 0 || s >= n {
            s = s < 0 ? (-s - 1) : (2 * n - 1 - s)
        }
        return s
    }

    @inline(__always)
    private static func transpose4x4(
        _ r0: SIMD4<Float>, _ r1: SIMD4<Float>, _ r2: SIMD4<Float>, _ r3: SIMD4<Float>
    ) -> (SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>) {
        let m = simd_transpose(simd_float4x4(r0, r1, r2, r3))
        return (m.columns.0, m.columns.1, m.columns.2, m.columns.3)
    }

    @inline(__always)
    private static func sum80(_ p: UnsafePointer<Float>) -> Float {
        var a0 = SIMD4<Float>.zero
        var a1 = SIMD4<Float>.zero
        var a2 = SIMD4<Float>.zero
        var a3 = SIMD4<Float>.zero
        var j = 0
        while j < 80 {
            let q = p + j
            a0 += UnsafeRawPointer(q).loadUnaligned(as: SIMD4<Float>.self)
            a1 += UnsafeRawPointer(q + 4).loadUnaligned(as: SIMD4<Float>.self)
            a2 += UnsafeRawPointer(q + 8).loadUnaligned(as: SIMD4<Float>.self)
            a3 += UnsafeRawPointer(q + 12).loadUnaligned(as: SIMD4<Float>.self)
            j &+= 16
        }
        let s = (a0 + a1) + (a2 + a3)
        return s[0] + s[1] + s[2] + s[3]
    }

    @inline(__always)
    private static func mean400(_ p: UnsafePointer<Float>) -> Float {
        var a0 = SIMD4<Float>.zero
        var a1 = SIMD4<Float>.zero
        var a2 = SIMD4<Float>.zero
        var a3 = SIMD4<Float>.zero
        var j = 0
        while j < 400 {
            let q = p + j
            a0 += UnsafeRawPointer(q).loadUnaligned(as: SIMD4<Float>.self)
            a1 += UnsafeRawPointer(q + 4).loadUnaligned(as: SIMD4<Float>.self)
            a2 += UnsafeRawPointer(q + 8).loadUnaligned(as: SIMD4<Float>.self)
            a3 += UnsafeRawPointer(q + 12).loadUnaligned(as: SIMD4<Float>.self)
            j &+= 16
        }
        let s = (a0 + a1) + (a2 + a3)
        return (s[0] + s[1] + s[2] + s[3]) / 400.0
    }

    // Valid for normal positive Float in [Float.ulpOfOne, Float.greatestFiniteMagnitude] (<= 1 ULP).
    @inline(__always)
    private static func fastLog4x2(
        _ x0: SIMD4<Float>, _ x1: SIMD4<Float>
    ) -> (SIMD4<Float>, SIMD4<Float>) {
        let cAdj = SIMD4<Int32>(repeating: 0x004afb0d)
        let c127 = SIMD4<Int32>(repeating: 127)
        let cMask = SIMD4<Int32>(repeating: 0x007fffff)
        let cBase = SIMD4<Int32>(repeating: 0x3f3504f3)
        let one = SIMD4<Float>(repeating: 1.0)

        let a0 = unsafeBitCast(x0, to: SIMD4<Int32>.self) &+ cAdj
        let a1 = unsafeBitCast(x1, to: SIMD4<Int32>.self) &+ cAdj
        let e0 = SIMD4<Float>((a0 &>> 23) &- c127)
        let e1 = SIMD4<Float>((a1 &>> 23) &- c127)
        let f0 = unsafeBitCast((a0 & cMask) &+ cBase, to: SIMD4<Float>.self) - one
        let f1 = unsafeBitCast((a1 & cMask) &+ cBase, to: SIMD4<Float>.self) - one

        let f0_2 = f0 * f0
        let f1_2 = f1 * f1
        let f0_4 = f0_2 * f0_2
        let f1_4 = f1_2 * f1_2
        let f0_3 = f0_2 * f0
        let f1_3 = f1_2 * f1

        let k0 = SIMD4<Float>(repeating: 3.3333331174e-1)
        let k1 = SIMD4<Float>(repeating: -2.4999993993e-1)
        let k2 = SIMD4<Float>(repeating: 2.0000714765e-1)
        let k3 = SIMD4<Float>(repeating: -1.6668057665e-1)
        let k4 = SIMD4<Float>(repeating: 1.4249322787e-1)
        let k5 = SIMD4<Float>(repeating: -1.2420140846e-1)
        let k6 = SIMD4<Float>(repeating: 1.1676998740e-1)
        let k7 = SIMD4<Float>(repeating: -1.1514610310e-1)
        let k8 = SIMD4<Float>(repeating: 7.0376836292e-2)

        let q0_0 = k0.addingProduct(k1, f0)
        let q0_1 = k0.addingProduct(k1, f1)
        let q1_0 = k2.addingProduct(k3, f0)
        let q1_1 = k2.addingProduct(k3, f1)
        let q2_0 = k4.addingProduct(k5, f0)
        let q2_1 = k4.addingProduct(k5, f1)
        let q3_0 = k6.addingProduct(k7, f0)
        let q3_1 = k6.addingProduct(k7, f1)

        let r0_0 = q0_0.addingProduct(q1_0, f0_2)
        let r0_1 = q0_1.addingProduct(q1_1, f1_2)
        let r1_0 = q2_0.addingProduct(q3_0, f0_2).addingProduct(k8, f0_4)
        let r1_1 = q2_1.addingProduct(q3_1, f1_2).addingProduct(k8, f1_4)
        let p0 = r0_0.addingProduct(r1_0, f0_4)
        let p1 = r0_1.addingProduct(r1_1, f1_4)

        let mHalf = SIMD4<Float>(repeating: -0.5)
        let ln2Lo = SIMD4<Float>(repeating: -2.12194440e-4)
        let ln2Hi = SIMD4<Float>(repeating: 0.693359375)

        var y0 = f0.addingProduct(mHalf, f0_2)
        var y1 = f1.addingProduct(mHalf, f1_2)
        y0 = y0.addingProduct(p0, f0_3)
        y1 = y1.addingProduct(p1, f1_3)
        y0 = y0.addingProduct(ln2Lo, e0)
        y1 = y1.addingProduct(ln2Lo, e1)
        y0 = y0.addingProduct(ln2Hi, e0)
        y1 = y1.addingProduct(ln2Hi, e1)
        return (y0, y1)
    }

    // Separate non-inlined pass prevents LLVM from splitting 128-bit .4s log ops into .2s around 4x4 transpose.
    @inline(never)
    private static func log80InPlace(_ melBuf: UnsafeMutablePointer<SIMD4<Float>>) {
        var b = 0
        while b < 80 {
            let (l0, l1) = fastLog4x2(melBuf[b], melBuf[b &+ 1])
            melBuf[b] = l0
            melBuf[b &+ 1] = l1
            b &+= 2
        }
    }

    @inline(never)
    private static func fft256(
        _ tw: UnsafePointer<Float>,
        _ re: UnsafeMutablePointer<SIMD4<Float>>,
        _ im: UnsafeMutablePointer<SIMD4<Float>>
    ) {
        @inline(__always)
        func bfly4(_ s: Int) {
            let r0 = re[s], i0 = im[s]
            let r1 = re[s &+ 1], i1 = im[s &+ 1]
            let r2 = re[s &+ 2], i2 = im[s &+ 2]
            let r3 = re[s &+ 3], i3 = im[s &+ 3]
            let a0r = r0 + r2, a0i = i0 + i2
            let a1r = r0 - r2, a1i = i0 - i2
            let a2r = r1 + r3, a2i = i1 + i3
            let a3r = r1 - r3, a3i = i1 - i3
            re[s] = a0r + a2r
            im[s] = a0i + a2i
            re[s &+ 1] = a1r + a3i
            im[s &+ 1] = a1i - a3r
            re[s &+ 2] = a0r - a2r
            im[s &+ 2] = a0i - a2i
            re[s &+ 3] = a1r - a3i
            im[s &+ 3] = a1i + a3r
        }

        @inline(__always)
        func bfly3(_ s: Int) {
            let r0 = re[s], i0 = im[s]
            let r1 = re[s &+ 1], i1 = im[s &+ 1]
            let r2 = re[s &+ 2], i2 = im[s &+ 2]
            let a0r = r0 + r2, a0i = i0 + i2
            let a1r = r0 - r2, a1i = i0 - i2
            re[s] = a0r + r1
            im[s] = a0i + i1
            re[s &+ 1] = a1r + i1
            im[s &+ 1] = a1i - r1
            re[s &+ 2] = a0r - r1
            im[s &+ 2] = a0i - i1
            re[s &+ 3] = a1r - i1
            im[s &+ 3] = a1i + r1
        }

        // Inputs k=200..<256 are zero-padded; in base-4 digit-reversed order only groups (g & 11) == 0 have non-zero slot 3.
        var blk = 0
        while blk < 256 {
            bfly4(blk)
            bfly3(blk &+ 4)
            bfly3(blk &+ 8)
            bfly3(blk &+ 12)
            bfly4(blk &+ 16)
            var s = blk &+ 20
            let end = blk &+ 64
            while s < end {
                bfly3(s)
                s &+= 4
            }
            blk &+= 64
        }

        do {
            let c1_1 = tw[9], s1_1 = tw[10], ns1_1 = tw[11]
            let c2_1 = tw[12], s2_1 = tw[13], ns2_1 = tw[14]
            let c3_1 = tw[15], s3_1 = tw[16], ns3_1 = tw[17]
            let invSqrt2 = Float(0.7071067811865475)
            let negInvSqrt2 = -invSqrt2
            let c1_3 = tw[27], s1_3 = tw[28], ns1_3 = tw[29]
            let c2_3 = tw[30], s2_3 = tw[31], ns2_3 = tw[32]
            let c3_3 = tw[33], s3_3 = tw[34], ns3_3 = tw[35]

            var base = 0
            while base < 256 {
                do {
                    let k0 = base, k1 = base &+ 4, k2 = base &+ 8, k3 = base &+ 12
                    let r0 = re[k0], i0 = im[k0], r1 = re[k1], i1 = im[k1]
                    let r2 = re[k2], i2 = im[k2], r3 = re[k3], i3 = im[k3]
                    let a0r = r0 + r2, a0i = i0 + i2, a1r = r0 - r2, a1i = i0 - i2
                    let a2r = r1 + r3, a2i = i1 + i3, a3r = r1 - r3, a3i = i1 - i3
                    re[k0] = a0r + a2r
                    im[k0] = a0i + a2i
                    re[k1] = a1r + a3i
                    im[k1] = a1i - a3r
                    re[k2] = a0r - a2r
                    im[k2] = a0i - a2i
                    re[k3] = a1r - a3i
                    im[k3] = a1i + a3r
                }
                do {
                    let k0 = base &+ 1, k1 = base &+ 5, k2 = base &+ 9, k3 = base &+ 13
                    let r0 = re[k0], i0 = im[k0]
                    let x1r = re[k1], x1i = im[k1], x2r = re[k2], x2i = im[k2], x3r = re[k3], x3i = im[k3]
                    let r1 = (x1r * c1_1).addingProduct(x1i, ns1_1), i1 = (x1r * s1_1).addingProduct(x1i, c1_1)
                    let r2 = (x2r * c2_1).addingProduct(x2i, ns2_1), i2 = (x2r * s2_1).addingProduct(x2i, c2_1)
                    let r3 = (x3r * c3_1).addingProduct(x3i, ns3_1), i3 = (x3r * s3_1).addingProduct(x3i, c3_1)
                    let a0r = r0 + r2, a0i = i0 + i2, a1r = r0 - r2, a1i = i0 - i2
                    let a2r = r1 + r3, a2i = i1 + i3, a3r = r1 - r3, a3i = i1 - i3
                    re[k0] = a0r + a2r
                    im[k0] = a0i + a2i
                    re[k1] = a1r + a3i
                    im[k1] = a1i - a3r
                    re[k2] = a0r - a2r
                    im[k2] = a0i - a2i
                    re[k3] = a1r - a3i
                    im[k3] = a1i + a3r
                }
                do {
                    let k0 = base &+ 2, k1 = base &+ 6, k2 = base &+ 10, k3 = base &+ 14
                    let r0 = re[k0], i0 = im[k0]
                    let x1r = re[k1], x1i = im[k1], x2r = re[k2], x2i = im[k2], x3r = re[k3], x3i = im[k3]
                    let r1 = (x1r + x1i) * invSqrt2, i1 = (x1i - x1r) * invSqrt2
                    let r3 = (x3i - x3r) * invSqrt2, i3 = (x3r + x3i) * negInvSqrt2
                    let a0r = r0 + x2i, a0i = i0 - x2r, a1r = r0 - x2i, a1i = i0 + x2r
                    let a2r = r1 + r3, a2i = i1 + i3, a3r = r1 - r3, a3i = i1 - i3
                    re[k0] = a0r + a2r
                    im[k0] = a0i + a2i
                    re[k1] = a1r + a3i
                    im[k1] = a1i - a3r
                    re[k2] = a0r - a2r
                    im[k2] = a0i - a2i
                    re[k3] = a1r - a3i
                    im[k3] = a1i + a3r
                }
                do {
                    let k0 = base &+ 3, k1 = base &+ 7, k2 = base &+ 11, k3 = base &+ 15
                    let r0 = re[k0], i0 = im[k0]
                    let x1r = re[k1], x1i = im[k1], x2r = re[k2], x2i = im[k2], x3r = re[k3], x3i = im[k3]
                    let r1 = (x1r * c1_3).addingProduct(x1i, ns1_3), i1 = (x1r * s1_3).addingProduct(x1i, c1_3)
                    let r2 = (x2r * c2_3).addingProduct(x2i, ns2_3), i2 = (x2r * s2_3).addingProduct(x2i, c2_3)
                    let r3 = (x3r * c3_3).addingProduct(x3i, ns3_3), i3 = (x3r * s3_3).addingProduct(x3i, c3_3)
                    let a0r = r0 + r2, a0i = i0 + i2, a1r = r0 - r2, a1i = i0 - i2
                    let a2r = r1 + r3, a2i = i1 + i3, a3r = r1 - r3, a3i = i1 - i3
                    re[k0] = a0r + a2r
                    im[k0] = a0i + a2i
                    re[k1] = a1r + a3i
                    im[k1] = a1i - a3r
                    re[k2] = a0r - a2r
                    im[k2] = a0i - a2i
                    re[k3] = a1r - a3i
                    im[k3] = a1i + a3r
                }
                base &+= 16
            }
        }

        var m = 16
        var twBase = 36
        while m <= 64 {
            let step = m << 2
            var base = 0
            while base < 256 {
                do {
                    let k0 = base, k1 = base &+ m, k2 = k1 &+ m, k3 = k2 &+ m
                    let r0 = re[k0], i0 = im[k0], r1 = re[k1], i1 = im[k1]
                    let r2 = re[k2], i2 = im[k2], r3 = re[k3], i3 = im[k3]
                    let a0r = r0 + r2, a0i = i0 + i2, a1r = r0 - r2, a1i = i0 - i2
                    let a2r = r1 + r3, a2i = i1 + i3, a3r = r1 - r3, a3i = i1 - i3
                    re[k0] = a0r + a2r
                    im[k0] = a0i + a2i
                    re[k1] = a1r + a3i
                    im[k1] = a1i - a3r
                    re[k2] = a0r - a2r
                    im[k2] = a0i - a2i
                    re[k3] = a1r - a3i
                    im[k3] = a1i + a3r
                }
                var j = 1
                var tp = tw + twBase + 9
                while j < m {
                    let k0 = base &+ j, k1 = k0 &+ m, k2 = k1 &+ m, k3 = k2 &+ m
                    let c1 = tp[0], s1 = tp[1], ns1 = tp[2]
                    let c2 = tp[3], s2 = tp[4], ns2 = tp[5]
                    let c3 = tp[6], s3 = tp[7], ns3 = tp[8]
                    let r0 = re[k0], i0 = im[k0]
                    let x1r = re[k1], x1i = im[k1]
                    let x2r = re[k2], x2i = im[k2]
                    let x3r = re[k3], x3i = im[k3]
                    let r1 = (x1r * c1).addingProduct(x1i, ns1), i1 = (x1r * s1).addingProduct(x1i, c1)
                    let r2 = (x2r * c2).addingProduct(x2i, ns2), i2 = (x2r * s2).addingProduct(x2i, c2)
                    let r3 = (x3r * c3).addingProduct(x3i, ns3), i3 = (x3r * s3).addingProduct(x3i, c3)
                    let a0r = r0 + r2, a0i = i0 + i2, a1r = r0 - r2, a1i = i0 - i2
                    let a2r = r1 + r3, a2i = i1 + i3, a3r = r1 - r3, a3i = i1 - i3
                    re[k0] = a0r + a2r
                    im[k0] = a0i + a2i
                    re[k1] = a1r + a3i
                    im[k1] = a1i - a3r
                    re[k2] = a0r - a2r
                    im[k2] = a0i - a2i
                    re[k3] = a1r - a3i
                    im[k3] = a1i + a3r
                    tp += 9
                    j &+= 1
                }
                base &+= step
            }
            twBase &+= m &* 9
            m <<= 2
        }
    }

    @inline(never)
    private static func unpack512(
        _ twU: UnsafePointer<Float>,
        _ re: UnsafePointer<SIMD4<Float>>,
        _ im: UnsafePointer<SIMD4<Float>>,
        _ pow: UnsafeMutablePointer<SIMD4<Float>>
    ) {
        let half = SIMD4<Float>(repeating: 0.5)
        var k = 1
        var tp = twU + 3
        // Mel filterbank [20 Hz, 7600 Hz] only reads FFT bins 1...243 (nk = 255...244 are unused).
        while k < 13 {
            let nk = 256 &- k
            let zr = re[k], zi = im[k], znr = re[nk], zni = im[nk]
            let er = half * (zr + znr), ei = half * (zi - zni)
            let or_ = half * (zi + zni), oi = half * (znr - zr)
            let c = tp[0], s = tp[1], ns = tp[2]
            let tr = (or_ * c).addingProduct(oi, ns)
            let ti = (or_ * s).addingProduct(oi, c)
            let ar = er + tr, ai = ei + ti
            pow[k] = (ar * ar).addingProduct(ai, ai)
            tp += 3
            k &+= 1
        }
        while k < 128 {
            let nk = 256 &- k
            let zr = re[k], zi = im[k], znr = re[nk], zni = im[nk]
            let er = half * (zr + znr), ei = half * (zi - zni)
            let or_ = half * (zi + zni), oi = half * (znr - zr)
            let c = tp[0], s = tp[1], ns = tp[2]
            let tr = (or_ * c).addingProduct(oi, ns)
            let ti = (or_ * s).addingProduct(oi, c)
            let ar = er + tr, ai = ei + ti
            let br = er - tr, bi = ti - ei
            pow[k] = (ar * ar).addingProduct(ai, ai)
            pow[nk] = (br * br).addingProduct(bi, bi)
            tp += 3
            k &+= 1
        }
        let rq = re[128], iq = im[128]
        pow[128] = (rq * rq).addingProduct(iq, iq)
    }

    @inline(never)
    private func melAndLog4Frames(
        _ pow: UnsafePointer<SIMD4<Float>>,
        _ melBuf: UnsafeMutablePointer<SIMD4<Float>>,
        _ outPtr: UnsafeMutablePointer<Float>,
        _ f0: Int,
        _ count: Int
    ) {
        let iStart = intervalStart
        let wR = wRise
        let wF = wFall
        let eps = SIMD4<Float>(repeating: Float.ulpOfOne)
        var maxEnergy = SIMD4<Float>.zero

        var prevRise = SIMD4<Float>.zero
        var i = Int(iStart[0])
        var end = Int(iStart[1])
        while i < end {
            prevRise.addProduct(pow[i], SIMD4<Float>(repeating: wR[i]))
            i &+= 1
        }

        var q = 1
        while q < 80 {
            var fall = prevRise
            var rise = SIMD4<Float>.zero
            end = Int(iStart[q &+ 1])
            while i < end {
                let p = pow[i]
                fall.addProduct(p, SIMD4<Float>(repeating: wF[i]))
                rise.addProduct(p, SIMD4<Float>(repeating: wR[i]))
                i &+= 1
            }
            let clamped = simd_max(fall, eps)
            melBuf[q &- 1] = clamped
            maxEnergy = simd_max(maxEnergy, clamped)
            prevRise = rise
            q &+= 1
        }

        var fall79 = prevRise
        end = Int(iStart[81])
        while i < end {
            fall79.addProduct(pow[i], SIMD4<Float>(repeating: wF[i]))
            i &+= 1
        }
        let clamped79 = simd_max(fall79, eps)
        melBuf[79] = clamped79
        maxEnergy = simd_max(maxEnergy, clamped79)

        if (maxEnergy.x + maxEnergy.y + maxEnergy.z + maxEnergy.w).isFinite {
            Self.log80InPlace(melBuf)
        } else {
            for b in 0..<80 {
                let v = melBuf[b]
                melBuf[b] = SIMD4<Float>(logf(v[0]), logf(v[1]), logf(v[2]), logf(v[3]))
            }
        }

        let d0 = outPtr + f0 * 80
        let d1 = d0 + 80
        let d2 = d1 + 80
        let d3 = d2 + 80
        if count == 4 {
            var b = 0
            while b < 80 {
                let (o0, o1, o2, o3) = Self.transpose4x4(
                    melBuf[b], melBuf[b &+ 1], melBuf[b &+ 2], melBuf[b &+ 3]
                )
                UnsafeMutableRawPointer(d0 + b).storeBytes(of: o0, as: SIMD4<Float>.self)
                UnsafeMutableRawPointer(d1 + b).storeBytes(of: o1, as: SIMD4<Float>.self)
                UnsafeMutableRawPointer(d2 + b).storeBytes(of: o2, as: SIMD4<Float>.self)
                UnsafeMutableRawPointer(d3 + b).storeBytes(of: o3, as: SIMD4<Float>.self)
                b &+= 4
            }
        } else {
            var b = 0
            while b < 80 {
                let val = melBuf[b]
                d0[b] = val[0]
                if count > 1 { d1[b] = val[1] }
                if count > 2 { d2[b] = val[2] }
                b &+= 1
            }
        }
    }

    private func processRange(
        sPtr: UnsafePointer<Float>,
        sampleCount: Int,
        padding: Int,
        outPtr: UnsafeMutablePointer<Float>,
        frameLo: Int,
        frameHi: Int
    ) -> Bool {
        // Four overlapping 400-sample frames span 880 values. Synthesize only boundary groups.
        let workBytes = (256 * 3 + 80) * MemoryLayout<SIMD4<Float>>.stride
        let scratch = UnsafeMutableRawPointer.allocate(byteCount: workBytes + 880 * MemoryLayout<Float>.stride, alignment: 16)
        defer { scratch.deallocate() }
        let edge = (scratch + workBytes).bindMemory(to: Float.self, capacity: 880)
        let re = scratch.bindMemory(to: SIMD4<Float>.self, capacity: 256 * 3 + 80)
        let im = re + 256
        let pow = im + 256
        let melBuf = pow + 256

        let wE = winE
        let wO = winO
        let dr = digitRev4
        let negPre = SIMD4<Float>(repeating: -0.97)

        var haveCache = false
        var c0: Float = 0
        var c1: Float = 0
        var c2: Float = 0

        var f = frameLo
        while f < frameHi {
            let count = min(4, frameHi - f)
            let start = f * 160 - 120 - padding
            let span = 400 + (count - 1) * 160
            let p0: UnsafePointer<Float>
            if start >= 0 && start + span <= sampleCount {
                p0 = sPtr + start
            } else {
                for j in 0..<span {
                    let index = Self.reflectIndex(start + j + padding, sampleCount + 2 * padding) - padding
                    edge[j] = (0..<sampleCount).contains(index) ? sPtr[index] : 0
                }
                p0 = UnsafePointer(edge)
            }
            let p1 = count > 1 ? p0 + 160 : p0
            let p2 = count > 2 ? p0 + 320 : p0
            let p3 = count > 3 ? p0 + 480 : p0

            let mVec: SIMD4<Float>
            if count == 4 {
                let b0: Float
                let b1: Float
                let b2: Float
                if haveCache {
                    b0 = c0
                    b1 = c1
                    b2 = c2
                } else {
                    b0 = Self.sum80(p0)
                    b1 = Self.sum80(p0 + 80)
                    b2 = Self.sum80(p0 + 160)
                }
                let b3 = Self.sum80(p0 + 240), b4 = Self.sum80(p0 + 320)
                let b5 = Self.sum80(p0 + 400), b6 = Self.sum80(p0 + 480)
                let b7 = Self.sum80(p0 + 560), b8 = Self.sum80(p0 + 640)
                let b9 = Self.sum80(p0 + 720), b10 = Self.sum80(p0 + 800)
                c0 = b8
                c1 = b9
                c2 = b10
                haveCache = true
                let s234 = b2 + b3 + b4
                let s456 = b4 + b5 + b6
                let s678 = b6 + b7 + b8
                mVec =
                    SIMD4<Float>(
                        b0 + b1 + s234,
                        s234 + b5 + b6,
                        s456 + b7 + b8,
                        s678 + b9 + b10
                    ) / 400.0
            } else {
                haveCache = false
                mVec = SIMD4<Float>(
                    Self.mean400(p0),
                    Self.mean400(p1),
                    Self.mean400(p2),
                    Self.mean400(p3)
                )
            }

            guard (mVec.x + mVec.y + mVec.z + mVec.w).isFinite else {
                return false
            }

            let v0 = UnsafeRawPointer(p0).loadUnaligned(as: SIMD4<Float>.self)
            let v1 = UnsafeRawPointer(p1).loadUnaligned(as: SIMD4<Float>.self)
            let v2 = UnsafeRawPointer(p2).loadUnaligned(as: SIMD4<Float>.self)
            let v3 = UnsafeRawPointer(p3).loadUnaligned(as: SIMD4<Float>.self)
            let (t0, t1, t2, t3) = Self.transpose4x4(v0, v1, v2, v3)
            let x0 = t0 - mVec, x1 = t1 - mVec, x2 = t2 - mVec, x3 = t3 - mVec
            let d0 = Int(dr[0]), d1 = Int(dr[1])
            re[d0] = x0.addingProduct(negPre, x0) * wE[0]
            im[d0] = x1.addingProduct(negPre, x0) * wO[0]
            re[d1] = x2.addingProduct(negPre, x1) * wE[1]
            im[d1] = x3.addingProduct(negPre, x2) * wO[1]
            var prev = x3
            var k = 2
            while k < 200 {
                let off = k << 1
                let r0 = UnsafeRawPointer(p0 + off).loadUnaligned(as: SIMD4<Float>.self)
                let r1 = UnsafeRawPointer(p1 + off).loadUnaligned(as: SIMD4<Float>.self)
                let r2 = UnsafeRawPointer(p2 + off).loadUnaligned(as: SIMD4<Float>.self)
                let r3 = UnsafeRawPointer(p3 + off).loadUnaligned(as: SIMD4<Float>.self)
                let (a0, a1, a2, a3) = Self.transpose4x4(r0, r1, r2, r3)
                let y0 = a0 - mVec, y1 = a1 - mVec, y2 = a2 - mVec, y3 = a3 - mVec
                let da = Int(dr[k]), db = Int(dr[k &+ 1])
                re[da] = y0.addingProduct(negPre, prev) * wE[k]
                im[da] = y1.addingProduct(negPre, y0) * wO[k]
                re[db] = y2.addingProduct(negPre, y1) * wE[k &+ 1]
                im[db] = y3.addingProduct(negPre, y2) * wO[k &+ 1]
                prev = y3
                k &+= 2
            }

            Self.fft256(twRadix4, re, im)
            Self.unpack512(twUnpack, re, im, pow)
            melAndLog4Frames(pow, melBuf, outPtr, f, count)
            f &+= 4
        }
        return true
    }
}
