# Telegram TinyASR

Choose a pack in **Settings > Models**. Both handle English. Each pack downloads independently and works offline once installed. Petal runs recognition when dictation stops or when you import a file.

| Model in Petal | Languages | Download | CLI ID |
| --- | --- | --- | --- |
| Telegram TinyASR | English, Russian, Ukrainian | 31.9 MiB | `telegram-tinyasr` |
| Telegram TinyASR Latin | English, Spanish, Italian, Portuguese | 30.7 MiB | `telegram-tinyasr-en-es-it-pt` |

The two downloads use [Telegram's quantized checkpoints](https://huggingface.co/TelegramMessenger/TinyASR) on Apple silicon with Metal 4 and macOS 26 or later. On earlier supported versions of macOS, Petal offers the first pack using the [Core ML conversion](https://huggingface.co/bitsbyteslab/TinyASR-CoreML) (about 93 MB). Petal hides unsupported options.

After you download a pack and select it for dictation or files, you can change **Settings > Recording > Spoken Language**. With Automatic, TinyASR follows the first supported language in your Mac’s preferred list and falls back to English. It does not identify the language from the audio. If you use separate models for dictation and files, a model that doesn’t support your language choice uses its automatic setting.

## Using the engine in another Swift app

The root Swift package exports the same `TinyASR` target that PetalKit builds. It has no external package dependencies. Include its resource bundle when distributing the app. Use `TinyASRPack.supportsMetal` before offering a Metal pack. Given a pack, fetch only its `files` from the pinned `repository`, `revision` and `subfolder`. Keep paths relative to that subfolder inside the model directory.

```swift
import Foundation
import TinyASR

actor DictationSession {
    private let engine: TinyASREngine

    init(directory: URL, pack: TinyASRPack) async throws {
        engine = try await TinyASREngine(folder: directory, pack: pack)
    }

    func transcribe(_ mono16kHz: [Float], language: String) throws -> String {
        try engine.transcribe(mono16kHz, language: language)
    }
}
```

Reuse the session for each recording. Input is normalized mono Float32 PCM at 16 kHz. Pass a language code from `pack.languages`. The engine reuses mutable scratch buffers, so serialize calls and release the session when switching packs.

For long imports, use `TinyASREngine.transcribeFile(read:decode:)`. In `read`, pass each successive PCM buffer to the receiver before reusing the buffer. In `decode`, call `engine.transcribe(_:language:)` with the same language throughout the file. The helper retains up to 90 seconds of input and 300 ms of lookahead to find a quiet cut. The final word stays in the recording even when a file ends just after a cut.

The engine adapts the [TinyASR reference implementation](https://github.com/dkaraush/tinyasr) to Swift. It computes 80 log-mel features per frame and runs a Zipformer encoder with either Metal or Core ML. For long recordings, overlapping windows share context and the decoder carries pending tokens across windows. Every 90 seconds or less, the engine splits near a low-energy interval to bound working memory. The [Apache 2.0 license and attribution](../PetalKit/Sources/TinyASR/Resources/TinyASR-LICENSE.txt) ship with the engine.

## Testing with saved audio

The regular package tests cover feature vectors, model selection, interrupted downloads and window boundaries. To download the supported packs and test speech synthesis, silence, switching languages and long audio, run the following command. It uses file output from macOS speech synthesis and requires no microphone.

```sh
PETAL_TEST_TINYASR=1 swift test --package-path PetalKit --filter TinyASR
```

Set `PETAL_TEST_TINYASR_COREML_DIR` to a directory containing the pinned Core ML files to exercise the fallback directly on a Metal 4 Mac.

To compare the full transcription pipeline with Cohere on the same audio, prepare a private JSON array. Each entry contains a set name, an absolute path to a readable audio file, a reference transcript and an optional language code (defaults to English). The `wav` field also accepts M4A. Keep recordings and manifests outside the checkout.

```json
[
  {"set":"eval","wav":"/path/to/clip.m4a","text":"The train leaves at noon.","language":"en"}
]
```

```sh
PETAL_TEST_ASR_EVAL=1 \
PETAL_ASR_EVAL_MODELS=telegram-tinyasr,telegram-tinyasr-en-es-it-pt,cohere-transcribe-2.0-nano \
PETAL_ASR_EVAL_MANIFEST="/path/to/manifest.json" \
PETAL_ASR_EVAL_REPEATS=5 \
swift test --package-path PetalKit -c release --filter SpeechModelEvaluationTests.evaluateSpeechModels
```

The test warms each model once and times file decoding, resampling and recognition. It reports the median and 95th percentile of per-file median times, audio seconds processed per second, normalized word error rate and failures. Use English for a comparison across both packs. Accuracy is measured against the supplied reference and can include mistakes from that reference. Keep tuning and evaluation recordings separate. Transcript logging is off unless `PETAL_ASR_EVAL_PRINT_TRANSCRIPTS=1`.
