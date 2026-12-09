import AVFoundation
@testable import CohereMetal
import FluidAudio
import Foundation
import Metal
import Testing

@Test
func cohereLoopDetectionCatchesConsecutiveAndDominantRepeats() {
    #expect(!Engine.hasLoop(""))
    #expect(!Engine.hasLoop("Hello world, this is a normal short sentence."))
    #expect(!Engine.hasLoop("We went to the store and bought apples, bananas, oranges, and pears for the weekend trip."))

    // Consecutive 1-word and multi-word repeats (>= 5x)
    #expect(Engine.hasLoop("yes yes yes yes yes yes yes yes yes yes"))
    #expect(Engine.hasLoop("and then and then and then and then and then"))
    #expect(Engine.hasLoop("one two three four one two three four one two three four one two three four one two three four"))

    // Dominant n-gram loop (>= 4x covering >= half of words)
    #expect(Engine.hasLoop("wait I think we should go back I think we should go back I think we should go back I think we should go back now"))
}

@Test
func cohereLanguageChunkSeparatorOmitsSpaceForChineseAndJapanese() {
    #expect(Engine.separator("en") == " ")
    #expect(Engine.separator("auto") == " ")
    #expect(Engine.separator("de") == " ")
    #expect(Engine.separator("zh") == "")
    #expect(Engine.separator("ja") == "")
}

@Test
func cohereQuietMidpointSelectsSilentRegionNearCenter() {
    var audio = [Float](repeating: 0.5, count: 16_000 * 10)
    // Place a 0.5s silent valley around 5.5s (inside the middle search window).
    for i in (16_000 * 5 + 4_000)..<(16_000 * 6) {
        audio[i] = 0
    }
    let cut = Engine.quietMidpoint(audio[...], win: 1600)
    #expect(cut >= 16_000 * 5 + 4_000)
    #expect(cut <= 16_000 * 6)
}

@Test
func coherePeakAmplitudeDetectsSilenceAndSignal() {
    let silence = [Float](repeating: 0, count: 16_000)
    #expect(Engine.peakAmplitude(silence[...]) < Engine.silencePeakThreshold)

    var quiet = [Float](repeating: 0, count: 16_000)
    quiet[1234] = -0.25
    #expect(abs(Engine.peakAmplitude(quiet[...]) - 0.25) < 1e-6)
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

    // Valid Nano config, but tensor offset points past weights.bin.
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
