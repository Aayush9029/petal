import AVFoundation
@testable import CohereMetal
import CustomDump
import FluidAudio
import Foundation
import Metal
import Testing

@Test
func cohereLoopDetectionCatchesConsecutiveAndDominantRepeats() {
    #expect(!Engine.hasLoop(""))
    #expect(!Engine.hasLoop("Hello world, this is a normal short sentence."))
    #expect(!Engine.hasLoop("We went to the store and bought apples, bananas, oranges, and pears for the weekend trip."))

    #expect(Engine.hasLoop("yes yes yes yes yes yes yes yes yes yes"))
    #expect(Engine.hasLoop("and then and then and then and then and then"))
    #expect(Engine.hasLoop("one two three four one two three four one two three four one two three four one two three four"))

    #expect(Engine.hasLoop("wait I think we should go back I think we should go back I think we should go back I think we should go back now"))
}

@Test
func cohereQuietMidpointSelectsSilentRegionNearCenter() {
    var audio = [Float](repeating: 0.5, count: 16_000 * 10)
    for i in (16_000 * 5 + 4_000)..<(16_000 * 6) {
        audio[i] = 0
    }
    let cut = Engine.quietMidpoint(audio[...], win: 1600)
    #expect(cut >= 16_000 * 5 + 4_000)
    #expect(cut <= 16_000 * 6)
}

@Test
func cohereBatchLayoutAgreesWithMetal() {
    #expect(MemoryLayout<Engine.DecState>.stride == 32)
    #expect(MemoryLayout<Engine.DecState>.offset(of: \.done) == 4)
    typealias Layout = MemoryLayout<Engine.BatchDecState>
    #expect(Layout.stride == 128)
    #expect(Layout.offset(of: \.allDone) == 8)
    #expect(Layout.offset(of: \.pos) == 32)
    #expect(Layout.offset(of: \.done) == 64)
    #expect(Layout.offset(of: \.encLen) == 96)
}

@Test
func cohereBatchQueueWaitsForCompletionBeforeReusingSlots() throws {
    var pending = Set<Int>()
    var completed = [Int]()
    var queue = DecodeQueue<Int>(wait: { slot in
        #expect(pending.remove(slot) != nil)
        completed.append(slot)
        return (nil, 0)
    }, readDone: { slot in
        #expect(!pending.contains(slot))
        return completed.count == 2 ? 1 : 0
    })
    try queue.submitEncoder(trackDone: true) { flag in
        let slot = try #require(flag)
        pending.insert(slot)
        return slot
    }
    let steps = try queue.runDecode(maxSteps: 64) { _, _, slot in
        #expect(pending.insert(slot).inserted)
        return slot
    }
    #expect(queue.drain() == nil)
    #expect(pending.isEmpty)
    expectNoDifference(completed, [0, 1, 0])
    #expect(steps == 16)
}

@Test
func cohereBatchQueueDrainsCommittedWorkAfterFailure() throws {
    var completed = [Int]()
    var queue = DecodeQueue<Int>(wait: { id in
        completed.append(id)
        return (id == 0 ? CancellationError() : nil, 0)
    }, readDone: { _ in 0 })
    #expect(throws: CancellationError.self) {
        try queue.runDecode(maxSteps: 32) { offset, _, _ in offset }
    }
    #expect(queue.drain() == nil)
    expectNoDifference(completed, [0, 8])
}

@Test
func cohereBatchProjectionSkipsFinishedAndMissingLanes() throws {
    guard #available(macOS 26, *), MTLCreateSystemDefaultDevice()?.supportsFamily(.apple7) == true else { return }
    let gpu = try GPU()
    func buffer<T: BitwiseCopyable>(_ values: [T]) throws -> MTLBuffer {
        try values.withUnsafeBytes { bytes in
            let base = try #require(bytes.baseAddress)
            return try #require(gpu.device.makeBuffer(bytes: base, length: bytes.count, options: .storageModeShared))
        }
    }
    let width = 1_024, rows = 8
    // Each nibble is a unit weight. A constant row normalizes to its sign, so each output is ±1,024.
    let weights = try buffer([UInt8](repeating: 0x11, count: width * rows / 2))
    let scales = try buffer([SIMD2<Float16>](repeating: SIMD2(1, 0), count: rows * width / 32))
    let norm = try buffer([Float](repeating: 1, count: width))
    for count in [4, 8] {
        let pipeline = try gpu.pipeline("gemv_q4_batch\(count)_r1", ints: [0: 0, 7: 32], bools: [4: true, 6: false])
        let input = try buffer((0..<count).flatMap { lane in
            [Float](repeating: lane.isMultiple(of: 2) ? 1 : -1, count: width)
        })
        let output = try buffer([Float16](repeating: -7, count: rows * count))
        let state = Engine.BatchDecState(activeCount: Int32(count - 1), activeMask: 0b1111_1011, maxLen: 5, eos: 3)
        var params = (Int32(rows), Int32(width), Int32(count), Int32(rows), Float(1), Float(1e-5))
        let cb = try #require(gpu.queue.makeCommandBuffer())
        let pass = try #require(cb.makeComputeCommandEncoder())
        pass.setComputePipelineState(pipeline)
        pass.setBuffer(weights, offset: 0, index: 0)
        pass.setBuffer(input, offset: 0, index: 1)
        pass.setBuffer(scales, offset: 0, index: 2)
        pass.setBuffer(output, offset: 0, index: 3)
        pass.setBytes(&params, length: 24, index: 4)
        pass.setBuffer(try buffer([state]), offset: 0, index: 5)
        pass.setBuffer(norm, offset: 0, index: 6)
        pass.setThreadgroupMemoryLength(count * (16 * 33 + 32 + 8) * 4, index: 0)
        pass.dispatchThreadgroups(MTLSize(width: 1, height: 1, depth: 1),
                                  threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
        pass.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()
        if let error = cb.error { throw error }
        let values = output.contents().assumingMemoryBound(to: Float16.self)
        for lane in 0..<count {
            let expected: Float16 = lane == 2 || lane == count - 1 ? -7 : (lane.isMultiple(of: 2) ? 1024 : -1024)
            #expect((0..<rows).allSatisfy { values[lane * rows + $0] == expected })
        }
    }
}

@Test(arguments: [true, false])
func cohereBatchFinishesEachLaneAndStopsIndirectDispatch(allFinishedInPrefill: Bool) throws {
    guard #available(macOS 26, *), MTLCreateSystemDefaultDevice()?.supportsFamily(.apple7) == true else { return }
    let gpu = try GPU()
    func buffer(_ count: Int, fill: Int32 = 0) throws -> MTLBuffer {
        let result = try #require(gpu.device.makeBuffer(length: count * 4, options: .storageModeShared))
        result.contents().bindMemory(to: Int32.self, capacity: count).initialize(repeating: fill, count: count)
        return result
    }
    let initialize = try gpu.pipeline("dec_batch_init")
    let advance = try gpu.pipeline("dec_next_batch")
    let copyDone = try gpu.pipeline("copy_done")
    let lane = Engine.DecState(pos: 2, done: allFinishedInPrefill ? 1 : 0, promptLen: 2, maxLen: 5, eos: 3)
    var inputs = [lane, lane, lane, lane]
    inputs[0].done = 1
    let slots = try #require(gpu.device.makeBuffer(
        bytes: inputs, length: MemoryLayout<Engine.DecState>.stride * inputs.count, options: .storageModeShared
    ))
    let state = try #require(gpu.device.makeBuffer(length: MemoryLayout<Engine.BatchDecState>.stride, options: .storageModeShared))
    let initial = Engine.BatchDecState(activeCount: 4, maxLen: 5, eos: 3)
    state.contents().storeBytes(of: initial, as: Engine.BatchDecState.self)
    let indirect = try buffer(3, fill: 1)
    let completion = try buffer(1, fill: -1)
    let tokens = try buffer(20, fill: -1)
    let embeddings = try buffer(4 * 1024 / 2)
    let hidden = try buffer(4 * 1024)
    let pairs = try buffer(4 * 2 * 2)
    let scores = pairs.contents().assumingMemoryBound(to: Int32.self)
    // Test prefill completion, EOS, a tie that runs to the cap, and an invalid token.
    let ids: [Int32] = [1, 2, 3, 3, 2, 1, .max, .max]
    for (i, token) in ids.enumerated() { scores[2 * i + 1] = token }

    let cb = try #require(gpu.queue.makeCommandBuffer())
    let pass = try #require(cb.makeComputeCommandEncoder())
    let grid = MTLSize(width: 1, height: 1, depth: 1)
    var dispatches: Int32 = 1, pairCount: Int32 = 2
    pass.setComputePipelineState(initialize)
    pass.setBuffer(slots, offset: 0, index: 0)
    pass.setBuffer(state, offset: 0, index: 1)
    pass.setBuffer(indirect, offset: 0, index: 2)
    pass.setBytes(&dispatches, length: 4, index: 3)
    pass.dispatchThreadgroups(grid, threadsPerThreadgroup: MTLSize(width: 32, height: 1, depth: 1))
    pass.setComputePipelineState(advance)
    pass.setBuffer(pairs, offset: 0, index: 0)
    pass.setBuffer(tokens, offset: 0, index: 1)
    pass.setBuffer(state, offset: 0, index: 2)
    pass.setBytes(&pairCount, length: 4, index: 3)
    pass.setBuffer(embeddings, offset: 0, index: 4)
    pass.setBuffer(hidden, offset: 0, index: 5)
    pass.setBuffer(indirect, offset: 0, index: 6)
    pass.setBytes(&dispatches, length: 4, index: 7)
    for _ in 0..<3 {
        pass.dispatchThreadgroups(grid, threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
    }
    pass.setComputePipelineState(copyDone)
    pass.setBuffer(state, offset: 8, index: 0)
    pass.setBuffer(completion, offset: 0, index: 1)
    pass.dispatchThreadgroups(grid, threadsPerThreadgroup: grid)
    pass.endEncoding()
    cb.commit()
    cb.waitUntilCompleted()
    if let error = cb.error { throw error }

    let output = tokens.contents().assumingMemoryBound(to: Int32.self)
    let expected: [Int32] = allFinishedInPrefill ? Array(repeating: -1, count: 20) : [
        -1, -1, -1, -1, -1,
        -1, -1, -1,  3, -1,
        -1, -1, -1,  1,  1,
        -1, -1, -1,  3, -1,
    ]
    expectNoDifference(Array(UnsafeBufferPointer(start: output, count: 20)), expected)
    #expect(completion.contents().load(as: Int32.self) == 1)
    let batch = state.contents().load(as: Engine.BatchDecState.self)
    #expect(batch.activeMask == 0 && batch.allDone == 1)
    let args = indirect.contents().assumingMemoryBound(to: Int32.self)
    expectNoDifference(Array(UnsafeBufferPointer(start: args, count: 3)), [0, 0, 0])
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["COHERE_METAL_DIR"]?.isEmpty == false))
func cohereBatchesMatchSerialDecodingAcrossSilenceAndPartialGroups() throws {
    let engine = try Engine()
    #expect(throws: (any Error).self) { try engine.stepCost(steps: 1, S: 0, idle: false) }
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let speech = try AudioConverter().resampleAudioFile(root.appending(path: "assets/e2e/conversational_a.wav"))
    let second = 16_000
    let silent = [Float](repeating: 0, count: 30 * second)
    var audio = [Float]()
    var parts = [String]()
    var tokens = 0
    var serialSteps = 0

    // Quiet edges put each cut at exactly 30 s. Vary the utterance length so lanes finish out of order.
    for (index, seconds) in [12, 4, 8, 6, 10, 5, 13, 7, 9, 11, 3].enumerated() {
        if index == 2 { audio += silent }
        var window = silent
        let speechPart = speech.prefix(seconds * second)
        window.replaceSubrange(second..<(second + speechPart.count), with: speechPart)
        let serial = try engine.transcribe(window, mode: .verbatim, language: "en")
        if !serial.text.isEmpty { parts.append(serial.text) }
        tokens += serial.timing.tokens
        serialSteps += serial.timing.steps
        audio += window

        let count = index + 1
        guard [3, 4, 5, 8, 9, 11].contains(count) else { continue }
        let result = try engine.transcribe(audio, mode: .verbatim, language: "en")
        expectNoDifference(result.text, parts.joined(separator: " "))
        expectNoDifference(result.timing.tokens, tokens)
        #expect(result.timing.steps < serialSteps)
    }

    let silence = try engine.transcribe(silent + silent + silent)
    #expect(silence.text.isEmpty && silence.timing.steps == 0)
    let repeated = try engine.transcribe(Array(audio.prefix(silent.count)), mode: .verbatim, language: "en")
    expectNoDifference(repeated.text, try #require(parts.first))
}

@Test
func cohereModelConfigDecodesNestedPetalFlatAndLegacyPrompts() throws {
    func configJSON(promptsJSON: String) -> Data {
        Data("""
        {
          "model": "CohereLabs/cohere-transcribe-2.0-nano",
          "mel": {"n_fft":512,"hop":160,"win":400,"bins":128,"preemphasis":0.97,"log_guard":1e-7,"norm_eps":1e-5,"max_clip_s":35,"overlap_s":5,"min_energy_window":1600},
          "encoder": {"layers":24,"dim":768,"heads":8,"ffn":2304,"conv_kernel":9,"eps":1e-5,"rope_theta":10000},
          "decoder": {"layers":4,"dim":1024,"heads":8,"kv_heads":4,"head_dim":128,"ffn":3072,"vocab":16384,"max_positions":4096,"eps":1e-5,"rope_theta":10000},
          "eos": 3,
          "max_length": 512,
          "prompts": \(promptsJSON)
        }
        """.utf8)
    }

    let nested = try JSONDecoder().decode(
        Model.Config.self,
        from: configJSON(promptsJSON: #"{"en":{"clean":[1,2],"verbatim":[1,3]},"ja":{"verbatim":[1,4]},"auto":{"verbatim":[1,5]}}"#)
    )
    #expect(nested.prompts["en"]?["clean"] == [1, 2])
    #expect(nested.prompts["ja"]?["verbatim"] == [1, 4])
    #expect(nested.prompts["auto"]?["verbatim"] == [1, 5])

    let petalFlat = try JSONDecoder().decode(
        Model.Config.self,
        from: configJSON(promptsJSON: #"{"clean":[1,2],"clean:en":[1,2],"verbatim:ja":[1,4],"verbatim:auto":[1,5]}"#)
    )
    #expect(petalFlat.prompts["en"]?["clean"] == [1, 2])
    #expect(petalFlat.prompts["ja"]?["verbatim"] == [1, 4])
    #expect(petalFlat.prompts["auto"]?["verbatim"] == [1, 5])

    let legacyFlat = try JSONDecoder().decode(
        Model.Config.self,
        from: configJSON(promptsJSON: #"{"clean":[1,2],"verbatim":[1,3]}"#)
    )
    #expect(legacyFlat.prompts["en"]?["clean"] == [1, 2])
    #expect(legacyFlat.prompts["en"]?["verbatim"] == [1, 3])
}

@Test
func cohereModelValidationRejectsDamagedOrOutOfBoundsBundles() throws {
    guard let device = MTLCreateSystemDefaultDevice() else { return }
    let dir = URL.temporaryDirectory.appending(path: "cohere-bad-bundle-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let pageSize = Int(getpagesize())
    try Data(count: pageSize).write(to: dir.appending(path: "weights.bin"))

    let badIndex = """
    {
      "config": {
        "model": "CohereLabs/cohere-transcribe-2.0-nano",
        "mel": {"n_fft":512,"hop":160,"win":400,"bins":128,"preemphasis":0.97,"log_guard":1e-7,"norm_eps":1e-5,"max_clip_s":35,"overlap_s":5,"min_energy_window":1600},
        "encoder": {"layers":24,"dim":768,"heads":8,"ffn":2304,"conv_kernel":9,"eps":1e-5,"rope_theta":10000},
        "decoder": {"layers":4,"dim":1024,"heads":8,"kv_heads":4,"head_dim":128,"ffn":3072,"vocab":16384,"max_positions":4096,"eps":1e-5,"rope_theta":10000},
        "eos": 3,
        "max_length": 512,
        "prompts": {"en": {"clean": [1, 2], "verbatim": [1, 3]}}
      },
      "tensors": {
        "mel.window": {"offset": \(pageSize), "shape": [400], "dtype": "f32"}
      }
    }
    """
    try Data(badIndex.utf8).write(to: dir.appending(path: "index.json"))

    #expect(throws: EngineError.self) {
        _ = try Model(device: device, folder: dir)
    }
}

@Test
func audioConverterMixesRightChannelIntoMonoOutput() throws {
    let url = URL.temporaryDirectory.appending(path: "stereo-right-only-\(UUID().uuidString).wav")
    defer { try? FileManager.default.removeItem(at: url) }

    let format = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 2, interleaved: false))
    let frames = 1600
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)))
    buffer.frameLength = AVAudioFrameCount(frames)
    let left = buffer.floatChannelData![0]
    let right = buffer.floatChannelData![1]
    for i in 0..<frames {
        left[i] = 0
        right[i] = 0.5 * sin(2 * Float.pi * 440 * Float(i) / 16_000)
    }

    let settings: [String: Any] = [
        AVFormatIDKey: kAudioFormatLinearPCM,
        AVSampleRateKey: 16_000,
        AVNumberOfChannelsKey: 2,
        AVLinearPCMBitDepthKey: 32,
        AVLinearPCMIsFloatKey: true,
        AVLinearPCMIsBigEndianKey: false,
        AVLinearPCMIsNonInterleaved: false,
    ]
    do {
        let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        try file.write(from: buffer)
    }

    let mono = try AudioConverter().resampleAudioFile(url)
    #expect(!mono.isEmpty)
    let peak = mono.map { abs($0) }.max() ?? 0
    #expect(peak > 0.15)
}
