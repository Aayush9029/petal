import AVFoundation
@preconcurrency import CoreML
import Foundation

/// Streaming ASR manager for Parakeet Unified 0.6B (FastConformer-RNNT).
///
/// Unlike the cache-aware engines (EOU, Nemotron), the unified model's encoder
/// is stateless: each step re-encodes a `[left | chunk | right]` audio window
/// whose chunked attention mask was baked in at conversion time. Only the
/// RNNT decoder LSTM state and the last emitted token persist across chunks,
/// so the streamed transcript matches the model's offline output closely
/// (word-for-word on validation audio).
///
/// Default context [70, 13, 13] encoder frames = 5.6 s left / 1.04 s chunk /
/// 1.04 s right → 2.08 s theoretical latency.
public actor StreamingUnifiedAsrManager {
    private let logger = AppLogger(category: "UnifiedStreaming")

    // Models
    private var encoder: MLModel?
    private var decoder: MLModel?
    private var jointDecision: MLModel?

    // Log-mel features are computed natively in Swift (`AudioMelSpectrogram` +
    // NeMo per_feature normalization); the model ships no CoreML preprocessor.
    // WER-equivalent to the original traced preprocessor on test-clean, ~17-21%
    // faster, and avoids the forced-CPU RangeDim mel stage.
    private var swiftMel: UnifiedMelExtractor?
    /// Encoder `prompt_id` (multilingual Nemotron checkpoint only).
    private var promptIdArray: MLMultiArray?

    // Components
    private let audioConverter = AudioConverter()
    private var tokenizer: Tokenizer?

    public let config: UnifiedConfig
    public let encoderPrecision: UnifiedEncoderPrecision

    // Rolling audio storage. `samples[0]` corresponds to global sample index
    // `samplesGlobalStart`; audio older than one window behind the consumed
    // position is trimmed.
    private var samples: [Float] = []
    private var samplesGlobalStart: Int = 0
    private var windower: UnifiedStreamingWindower

    // Greedy RNNT loop; its LSTM state persists across chunks.
    private var rnntDecoder: UnifiedRnntDecoder?

    // Accumulated token IDs and the incrementally built transcript.
    // The transcript is appended per chunk instead of re-decoding the full
    // token history (which would be O(n^2) over a long session — this
    // engine is intended to run for hours).
    private var accumulatedTokenIds: [Int] = []
    private var transcriptCache: String = ""
    // Per-token timings (start/end in seconds) since the last `consumeTokenTimings()`.
    // The greedy RNNT decoder already reports each emission's global encoder frame;
    // surfacing it lets downstream consumers do word→speaker attribution without
    // re-decoding. RNNT tokens are emitted AT a frame (no intrinsic duration), so
    // each token's `endTime` is back-filled to the next token's start; the frontier
    // token gets a provisional one-frame end until the next emission arrives.
    // Drained by `consumeTokenTimings()` so it stays bounded over hour-long streams.
    private var pendingTokenTimings: [TokenTiming] = []

    private var partialCallback: (@Sendable (String) -> Void)?

    /// See `setEncoderOutputCallback(_:)`.
    private var onEncoderOutput: StreamingEncoderOutputCallback?
    private var processedChunks: Int = 0

    // Vocabulary boosting (issue #851). The CTC spotter needs the segment's
    // raw audio and the rescorer segment-local token timings, so while
    // boosting is enabled the manager retains audio and timings for the
    // not-yet-rescored tail of the stream and rescores it one word-aligned
    // segment at a time (~15 s, matching the sliding-window batch cadence)
    // instead of per 1 s chunk — CTC keyword spans would straddle chunk
    // seams and a per-chunk CTC pass would dominate the step budget.
    private(set) var vocabularyBoosting: VocabularyBoostingSession?
    // Transcript already rescored (immutable prefix). The un-rescored tail
    // is the concatenation of `vocabTimings` token texts.
    private var rescoredTranscript: String = ""
    // Token timings (global clock) for the un-rescored tail.
    private var vocabTimings: [TokenTiming] = []
    // Audio backing the un-rescored tail; `vocabAudio[0]` is global sample
    // `vocabAudioGlobalStart`.
    private var vocabAudio: [Float] = []
    private var vocabAudioGlobalStart: Int = 0
    /// Un-rescored audio needed before a segment rescore is attempted.
    private let vocabSegmentSeconds: Double = 15.0
    /// Audio kept before the first pending token when a segment is released,
    /// so the next CTC pass sees the word's onset.
    private let vocabPreRollSeconds: Double = 1.0
    // Replacement decisions from the segments rescored since the last drain.
    private var pendingVocabReplacements: [VocabularyRescorer.RescoringResult] = []

    public private(set) var mlConfiguration: MLModelConfiguration

    public init(
        configuration: MLModelConfiguration? = nil,
        config: UnifiedConfig = UnifiedConfig(),
        encoderPrecision: UnifiedEncoderPrecision = .int8
    ) {
        self.mlConfiguration = configuration ?? MLModelConfigurationUtils.defaultConfiguration()
        self.config = config
        self.encoderPrecision = encoderPrecision
        self.windower = UnifiedStreamingWindower(config: config)
    }

    // MARK: - Loading

    /// Native Accelerate/BLAS prediction & joint networks (zero CoreML calls in decode loop).
    private var nativeDecoder: NativeParakeetDecoder?
    private var nativeJoint: NativeParakeetJoint?

    /// Load models from a directory containing the parakeet_unified_* bundles and vocab.json.
    public func loadModels(from directory: URL) async throws {
        logger.info("Loading \(config.family.displayName) CoreML models from \(directory.path)...")

        let names = config.family
        let cpuConfig = MLModelConfiguration()
        cpuConfig.computeUnits = .cpuOnly
        let encoderConfig: MLModelConfiguration
        if encoderPrecision == .int8, mlConfiguration.computeUnits == .all {
            encoderConfig = MLModelConfiguration()
            encoderConfig.computeUnits = .cpuAndNeuralEngine
        } else {
            encoderConfig = mlConfiguration
        }

        let encoderURL = directory.appendingPathComponent(
            names.streamingEncoderFile(precision: encoderPrecision, contextSuffix: config.contextSuffix)
        )
        let decoderURL = directory.appendingPathComponent(names.decoderFile)
        let jointURL = directory.appendingPathComponent(names.jointDecisionFile)
        let vocabURL = directory.appendingPathComponent(names.vocab)

        // Load encoder concurrently with native decoder/joint weights and tokenizer.
        async let encoderTask: MLModel = {
            do {
                return try await MLModel.load(contentsOf: encoderURL, configuration: encoderConfig)
            } catch {
                if encoderPrecision == .int8 {
                    logger.error(
                        "int8 unified encoder failed to load. On some A-series chips (A16 verified) it cannot build an execution plan on any compute unit even from an intact download — retry with encoderPrecision: .fp16 (issue #828). Underlying error: \(error.localizedDescription)"
                    )
                }
                throw error
            }
        }()
        async let nativeDecTask: NativeParakeetDecoder? = Task.detached(priority: .userInitiated) {
            NativeParakeetDecoder(modelDirectory: decoderURL)
        }.value
        async let nativeJointTask: NativeParakeetJoint? = Task.detached(priority: .userInitiated) {
            NativeParakeetJoint(modelDirectory: jointURL, numDurations: 0)
        }.value
        async let tokenizerTask: Tokenizer = Task.detached(priority: .userInitiated) {
            try Tokenizer(vocabPath: vocabURL)
        }.value

        let loadedEncoder = try await encoderTask
        let loadedNativeDec = await nativeDecTask
        let loadedNativeJoint = await nativeJointTask
        let loadedTokenizer = try await tokenizerTask

        self.encoder = loadedEncoder
        self.tokenizer = loadedTokenizer
        self.promptIdArray = try config.family.promptId.map { id in
            let array = try MLMultiArray(shape: [1], dataType: .int32)
            array.dataPointer.bindMemory(to: Int32.self, capacity: 1)[0] = Int32(id)
            return array
        }

        if let nativeDec = loadedNativeDec, let nativeJnt = loadedNativeJoint {
            self.nativeDecoder = nativeDec
            self.nativeJoint = nativeJnt
            self.decoder = nil
            self.jointDecision = nil
            self.rnntDecoder = UnifiedRnntDecoder(
                nativeDecoder: nativeDec, nativeJoint: nativeJnt, config: config
            )
        } else {
            async let decModel = MLModel.load(contentsOf: decoderURL, configuration: cpuConfig)
            async let jntModel = MLModel.load(contentsOf: jointURL, configuration: cpuConfig)
            let d = try await decModel
            let j = try await jntModel
            self.decoder = d
            self.jointDecision = j
            self.rnntDecoder = try UnifiedRnntDecoder(
                decoderModel: d, jointDecisionModel: j, config: config
            )
        }
        self.swiftMel = UnifiedMelExtractor(windowSamples: config.windowSamples, nMels: config.melFeatures)

        logger.info("\(config.family.displayName) models loaded (latency \(config.latencyMs)ms).")
    }

    /// Download models from HuggingFace (if needed) and load them.
    public func loadModels(
        to directory: URL? = nil,
        configuration: MLModelConfiguration? = nil,
        progressHandler: ProgressHandler? = nil
    ) async throws {
        if let configuration {
            self.mlConfiguration = configuration
        }

        let repo = config.family.repo
        let modelsBaseDir =
            directory
            ?? FileManager.default.urls(
                for: .applicationSupportDirectory, in: .userDomainMask
            ).first!
            .appendingPathComponent("FluidAudio", isDirectory: true)
            .appendingPathComponent("Models", isDirectory: true)

        let cacheDir = modelsBaseDir.appendingPathComponent(repo.folderName)
        // Each [L,C,R] tier is a distinct encoder bundle (the attention mask is
        // baked in at conversion), so the cache check and download both target
        // this config's specific encoder rather than the default 70_13_13.
        let encoderFile = config.family.streamingEncoderFile(
            precision: encoderPrecision, contextSuffix: config.contextSuffix)

        // Completeness-checked download + purge-and-retry on load failure: a
        // bare directory-existence gate mistook an interrupted encoder fetch
        // for a warm cache and bricked loading permanently (issue #819).
        try await ModelHub.loadWithRecovery(
            repo, directory: modelsBaseDir,
            requiredFiles: [
                encoderFile,
                config.family.decoderFile,
                config.family.jointDecisionFile,
                config.family.vocab,
            ],
            variant: encoderPrecision == .fp16 ? "fp16" : nil,
            progressHandler: progressHandler
        ) {
            try await self.loadModels(from: cacheDir)
        }
    }

    // MARK: - Vocabulary Boosting

    /// Configure vocabulary boosting for streaming transcription.
    ///
    /// When configured, the transcript is rescored against CTC acoustic
    /// evidence in word-aligned segments of roughly `vocabSegmentSeconds`:
    /// corrections surface retroactively through `getPartialTranscript()` /
    /// the partial callback, and the tail is always rescored by `finish()`.
    /// Call before streaming starts. Same pipeline as
    /// `SlidingWindowAsrManager.configureVocabularyBoosting`.
    ///
    /// - Parameters:
    ///   - vocabulary: Custom vocabulary context with terms to detect
    ///     (tokenize via `CustomVocabularyContext.loadWithCtcTokens`)
    ///   - ctcModels: Pre-loaded CTC models for keyword spotting;
    ///     `tokenizer.json` is read from `ctcModels.directory` (or
    ///     `CtcModels.defaultCacheDirectory(for:)` when `nil`)
    ///   - config: Optional rescorer configuration (default:
    ///     `VocabularyBoostingSession.itnDefaultConfig` — this engine's ITN
    ///     output needs the #702 spotter-rescue similarity floors)
    ///   - thresholds: Rescoring thresholds (default: vocabulary-size defaults)
    /// - Throws: Error if rescorer initialization fails
    public func configureVocabularyBoosting(
        vocabulary: CustomVocabularyContext,
        ctcModels: CtcModels,
        config: VocabularyRescorer.Config? = nil,
        thresholds: VocabularyBoostingSession.Thresholds = .default
    ) async throws {
        self.vocabularyBoosting = try await VocabularyBoostingSession(
            vocabulary: vocabulary, ctcModels: ctcModels,
            config: config ?? VocabularyBoostingSession.itnDefaultConfig, thresholds: thresholds
        )
        // Anchor the retained-audio clock at the current stream position and
        // freeze any text decoded before boosting was enabled: audio for it
        // was not retained, so it can never be rescored.
        vocabAudio.removeAll()
        vocabAudioGlobalStart = samplesGlobalStart + samples.count
        rescoredTranscript += transcriptCache
        transcriptCache = ""
        logger.info("Vocabulary boosting configured with \(vocabulary.terms.count) terms")
    }

    // MARK: - Streaming API

    public func appendAudio(_ buffer: AVAudioPCMBuffer) throws {
        let converted = try audioConverter.resampleBuffer(buffer)
        samples.append(contentsOf: converted)
        if vocabularyBoosting != nil {
            vocabAudio.append(contentsOf: converted)
        }
    }

    /// Process as many complete chunks as the buffered audio allows.
    public func processBufferedAudio() async throws {
        try await processAvailableWindows(isFinal: false)
        await maybeRescoreSegment(force: false)
    }

    /// Flush remaining audio and return the final transcript.
    public func finish() async throws -> String {
        guard tokenizer != nil else { throw ASRError.notInitialized }
        try await processAvailableWindows(isFinal: true)
        await maybeRescoreSegment(force: true)
        return currentTranscript()
    }

    public func getPartialTranscript() -> String {
        currentTranscript()
    }

    /// Returns the per-token timings (start/end in seconds) accumulated since the
    /// previous call and clears them, so the buffer stays bounded over long
    /// streams. Call after `processBufferedAudio()` / `finish()` to drain the
    /// timings for the audio decoded so far. Each `TokenTiming` carries the global
    /// encoder frame the RNNT decoder records per emission, for downstream
    /// word→speaker attribution. The final token of a drained batch may carry a
    /// provisional one-frame `endTime` (the next emission's start is not yet known).
    public func consumeTokenTimings() -> [TokenTiming] {
        defer { pendingTokenTimings.removeAll(keepingCapacity: true) }
        return pendingTokenTimings
    }

    /// Word-level timings since the previous call, draining the same buffer as
    /// `consumeTokenTimings()` (call one or the other per cycle). Sub-word tokens
    /// are grouped on their `▁` / leading-space boundaries; each word spans its
    /// first sub-word's start to its last sub-word's end. Useful for streaming
    /// diarized ASR (word→speaker attribution).
    public func consumeWordTimings() -> [WordTiming] {
        buildWordTimings(from: consumeTokenTimings())
    }

    /// Returns the vocabulary replacements applied since the previous call and
    /// clears them, draining the same way `consumeTokenTimings()` does so the
    /// buffer stays bounded over long streams. Each decision carries the
    /// decoded word the term displaced and the scores behind the replacement,
    /// which `finish()`'s transcript cannot express. Empty when boosting is not
    /// configured, or when no segment has been rescored since the last call.
    /// Each decision's `wordRange` / `tokenRange` is relative to the segment it
    /// was rescored in, not to the stream, so it does not index the output of
    /// `consumeTokenTimings()`.
    public func consumeVocabularyReplacements() -> [VocabularyRescorer.RescoringResult] {
        defer { pendingVocabReplacements.removeAll(keepingCapacity: true) }
        return pendingVocabReplacements
    }

    public func reset() async throws {
        samples.removeAll()
        samplesGlobalStart = 0
        windower.reset()
        accumulatedTokenIds.removeAll()
        transcriptCache = ""
        pendingTokenTimings.removeAll()
        processedChunks = 0
        rescoredTranscript = ""
        vocabTimings.removeAll()
        vocabAudio.removeAll()
        vocabAudioGlobalStart = 0
        pendingVocabReplacements.removeAll()
        try rnntDecoder?.reset()
    }

    public func cleanup() async {
        try? await reset()
        encoder = nil
        decoder = nil
        jointDecision = nil
        nativeDecoder = nil
        nativeJoint = nil
        rnntDecoder = nil
        tokenizer = nil
        swiftMel = nil
        logger.info("StreamingUnifiedAsrManager resources cleaned up")
    }

    // MARK: - Offline Batch-Window Transcription

    /// Transcribe complete 16 kHz mono audio using the loaded streaming encoder in multi-chunk
    /// batch-window mode.
    ///
    /// Because the streaming encoder's baked chunked attention mask gives every chunk within
    /// `[0 ..< leftFrames + chunkFrames]` full causal left context and `rightFrames` right context,
    /// one encoder pass computes up to `leftFrames + chunkFrames` frames (e.g. 77 frames = 6.16 s)
    /// instead of `chunkFrames` (7 frames = 0.56 s). Subsequent windows overlap by `leftOverlapFrames`
    /// (aligned to `chunkFrames`) while carrying persistent RNNT LSTM state seamlessly across windows.
    public func transcribeOffline(
        _ audioSamples: [Float],
        leftOverlapFrames: Int? = nil,
        maxEncoderConcurrency: Int = 3
    ) async throws -> String {
        guard let swiftMel, let encoder, let rnntDecoder, let tokenizer else {
            throw ASRError.notInitialized
        }
        guard !audioSamples.isEmpty else { return "" }

        try rnntDecoder.reset()
        defer { try? rnntDecoder.reset() }

        let decodableCapacity = config.leftFrames + config.chunkFrames
        let chunkFrames = max(1, config.chunkFrames)
        let defaultOverlap = min(config.leftFrames, 4 * chunkFrames)
        let requestedOverlap = leftOverlapFrames ?? defaultOverlap
        // Align overlap to a multiple of chunkFrames so chunk boundaries match the baked attention mask.
        let alignedOverlap = max(0, min(requestedOverlap / chunkFrames * chunkFrames, decodableCapacity - chunkFrames))

        struct OfflineWindowPlan: Sendable {
            let index: Int
            let bufferStartFrame: Int
            let bufferStartSample: Int
            let bufferEndSample: Int
            let localDecodeStart: Int
            let isLast: Bool
        }

        var plans: [OfflineWindowPlan] = []
        var decodedUpToFrame = 0
        var windowIdx = 0
        while true {
            let bufferStartFrame = windowIdx == 0 ? 0 : max(0, decodedUpToFrame - alignedOverlap)
            let bufferStartSample = bufferStartFrame * config.frameSamples
            let bufferEndSample = min(audioSamples.count, bufferStartSample + config.windowSamples)
            let isLast = bufferEndSample >= audioSamples.count
            let localDecodeStart = decodedUpToFrame - bufferStartFrame
            plans.append(
                OfflineWindowPlan(
                    index: windowIdx,
                    bufferStartFrame: bufferStartFrame,
                    bufferStartSample: bufferStartSample,
                    bufferEndSample: bufferEndSample,
                    localDecodeStart: localDecodeStart,
                    isLast: isLast
                )
            )
            if isLast { break }
            decodedUpToFrame = bufferStartFrame + decodableCapacity
            windowIdx += 1
        }

        var allTokenIds: [Int] = []
        let promptId = self.promptIdArray

        if plans.count == 1 {
            let plan = plans[0]
            let validCount = plan.bufferEndSample - plan.bufferStartSample
            let (mel, melLength) = try audioSamples.withUnsafeBufferPointer { src in
                let slice = UnsafeBufferPointer(start: src.baseAddress! + plan.bufferStartSample, count: validCount)
                return try swiftMel.features(audioSlice: slice, validCount: validCount, endsAudio: plan.isLast)
            }
            let encoderOutput = try await encoder.prediction(
                from: UnifiedEncoderFeatureProvider(mel: mel, melLength: melLength, promptId: promptId)
            )
            guard let encoded = encoderOutput.featureValue(for: "encoder")?.multiArrayValue,
                let encodedLength = encoderOutput.featureValue(for: "encoder_length")?.multiArrayValue
            else {
                throw ASRError.processingFailed("Unified encoder failed to produce output")
            }
            let encLen = min(encodedLength.dataPointer.load(as: Int32.self), Int32(encoded.shape[2].intValue))
            let endFrame = Int(encLen)
            if endFrame > plan.localDecodeStart {
                let emissions = try rnntDecoder.decode(
                    encoded: encoded,
                    frameRange: plan.localDecodeStart..<endFrame,
                    globalFrameOffset: plan.bufferStartFrame
                )
                allTokenIds.reserveCapacity(emissions.count)
                for e in emissions { allTokenIds.append(e.token) }
            }
            return tokenizer.decode(ids: allTokenIds)
        }

        // Multi-window: pipeline mel + encoder concurrently with pooled worker buffers
        // while feeding windows in order into persistent RNNT state.
        struct EncodedWindow: @unchecked Sendable {
            let index: Int
            let slot: Int
            let encoded: MLMultiArray
            let encoderLength: Int
        }

        final class WorkerSlot: @unchecked Sendable {
            let buffers: UnifiedMelExtractor.WorkerBuffers
            let provider: UnifiedEncoderFeatureProvider
            init(buffers: UnifiedMelExtractor.WorkerBuffers, promptId: MLMultiArray?) {
                self.buffers = buffers
                self.provider = UnifiedEncoderFeatureProvider(
                    mel: buffers.melArray, melLength: buffers.lengthArray, promptId: promptId
                )
            }
        }

        let immutablePlans = plans
        let concurrency = max(1, min(maxEncoderConcurrency, immutablePlans.count))
        var slots: [WorkerSlot] = []
        slots.reserveCapacity(concurrency)
        for _ in 0..<concurrency {
            slots.append(WorkerSlot(buffers: try swiftMel.makeWorkerBuffers(), promptId: promptId))
        }
        let immutableSlots = slots
        nonisolated(unsafe) let sharedEncoder = encoder

        var ready: [Int: EncodedWindow] = [:]
        ready.reserveCapacity(concurrency + 1)
        var nextDecodeIndex = 0

        try await withThrowingTaskGroup(of: EncodedWindow.self) { group in
            var nextSubmit = 0

            while nextSubmit < concurrency {
                let plan = immutablePlans[nextSubmit]
                let slotIdx = nextSubmit
                let worker = immutableSlots[slotIdx]
                nextSubmit += 1
                group.addTask {
                    try Task.checkCancellation()
                    let validCount = plan.bufferEndSample - plan.bufferStartSample
                    _ = try audioSamples.withUnsafeBufferPointer { src in
                        let slice = UnsafeBufferPointer(
                            start: src.baseAddress! + plan.bufferStartSample, count: validCount
                        )
                        return try swiftMel.features(
                            audioSlice: slice, validCount: validCount, endsAudio: plan.isLast, buffers: worker.buffers
                        )
                    }
                    let encoderOutput = try await sharedEncoder.prediction(from: worker.provider)
                    guard let encoded = encoderOutput.featureValue(for: "encoder")?.multiArrayValue,
                        let encodedLength = encoderOutput.featureValue(for: "encoder_length")?.multiArrayValue
                    else {
                        throw ASRError.processingFailed("Unified encoder failed to produce output")
                    }
                    let encLen = min(
                        Int(encodedLength.dataPointer.load(as: Int32.self)),
                        encoded.shape[2].intValue
                    )
                    return EncodedWindow(index: plan.index, slot: slotIdx, encoded: encoded, encoderLength: encLen)
                }
            }

            while let completed = try await group.next() {
                ready[completed.index] = completed
                if nextSubmit < immutablePlans.count {
                    let plan = immutablePlans[nextSubmit]
                    let slotIdx = completed.slot
                    let worker = immutableSlots[slotIdx]
                    nextSubmit += 1
                    group.addTask {
                        try Task.checkCancellation()
                        let validCount = plan.bufferEndSample - plan.bufferStartSample
                        _ = try audioSamples.withUnsafeBufferPointer { src in
                            let slice = UnsafeBufferPointer(
                                start: src.baseAddress! + plan.bufferStartSample, count: validCount
                            )
                            return try swiftMel.features(
                                audioSlice: slice, validCount: validCount, endsAudio: plan.isLast, buffers: worker.buffers
                            )
                        }
                        let encoderOutput = try await sharedEncoder.prediction(from: worker.provider)
                        guard let encoded = encoderOutput.featureValue(for: "encoder")?.multiArrayValue,
                            let encodedLength = encoderOutput.featureValue(for: "encoder_length")?.multiArrayValue
                        else {
                            throw ASRError.processingFailed("Unified encoder failed to produce output")
                        }
                        let encLen = min(
                            Int(encodedLength.dataPointer.load(as: Int32.self)),
                            encoded.shape[2].intValue
                        )
                        return EncodedWindow(index: plan.index, slot: slotIdx, encoded: encoded, encoderLength: encLen)
                    }
                }
                while let item = ready.removeValue(forKey: nextDecodeIndex) {
                    let plan = immutablePlans[nextDecodeIndex]
                    let localEnd =
                        plan.isLast
                        ? item.encoderLength
                        : min(decodableCapacity, item.encoderLength - config.rightFrames)
                    if localEnd > plan.localDecodeStart {
                        let emissions = try rnntDecoder.decode(
                            encoded: item.encoded,
                            frameRange: plan.localDecodeStart..<localEnd,
                            globalFrameOffset: plan.bufferStartFrame
                        )
                        for e in emissions { allTokenIds.append(e.token) }
                    }
                    nextDecodeIndex += 1
                }
            }
        }

        while let item = ready.removeValue(forKey: nextDecodeIndex) {
            let plan = immutablePlans[nextDecodeIndex]
            let localEnd =
                plan.isLast
                ? item.encoderLength
                : min(decodableCapacity, item.encoderLength - config.rightFrames)
            if localEnd > plan.localDecodeStart {
                let emissions = try rnntDecoder.decode(
                    encoded: item.encoded,
                    frameRange: plan.localDecodeStart..<localEnd,
                    globalFrameOffset: plan.bufferStartFrame
                )
                for e in emissions { allTokenIds.append(e.token) }
            }
            nextDecodeIndex += 1
        }
        return tokenizer.decode(ids: allTokenIds)
    }

    // MARK: - Pipeline

    private func processAvailableWindows(isFinal: Bool) async throws {
        guard swiftMel != nil, encoder != nil, rnntDecoder != nil else {
            throw ASRError.notInitialized
        }

        while let plan = windower.nextWindow(
            totalSamples: samplesGlobalStart + samples.count, isFinal: isFinal
        ) {
            try await processWindow(plan)
            trimSamples()
        }
    }

    private func processWindow(_ plan: UnifiedStreamingWindower.WindowPlan) async throws {
        guard let swiftMel = swiftMel, let encoder = encoder else {
            throw ASRError.notInitialized
        }

        // 1. Locate valid slice inside the rolling buffer (no zero-padded copy needed).
        let localStart = plan.bufferStart - samplesGlobalStart
        let localEnd = plan.bufferEnd - samplesGlobalStart
        guard localStart >= 0, localEnd <= samples.count else {
            throw ASRError.processingFailed("Streaming window out of range (trimmed too aggressively)")
        }
        let validCount = localEnd - localStart

        // 2. Window → mel (Accelerate FastMelSpectrogram + per_feature norm directly into MLMultiArray).
        let (mel, melLength) = try samples.withUnsafeBufferPointer { src in
            let slice = UnsafeBufferPointer(start: src.baseAddress! + localStart, count: validCount)
            return try swiftMel.features(audioSlice: slice, validCount: validCount, endsAudio: plan.endsAudio)
        }

        // 3. Streaming encoder (chunked attention mask baked in)
        let encoderOutput = try await encoder.prediction(
            from: UnifiedEncoderFeatureProvider(mel: mel, melLength: melLength, promptId: promptIdArray)
        )
        guard let encoded = encoderOutput.featureValue(for: "encoder")?.multiArrayValue,
            let encodedLength = encoderOutput.featureValue(for: "encoder_length")?.multiArrayValue
        else {
            throw ASRError.processingFailed("Unified encoder failed to produce output")
        }

        // 4. Greedy RNNT decode over the new frames only.
        let encoderLength = min(encodedLength[0].intValue, encoded.shape[2].intValue)
        guard let range = windower.decodeRange(encoderLength: encoderLength, plan: plan),
            let rnntDecoder = rnntDecoder
        else {
            processedChunks += 1
            return
        }

        // Feature-consumer hook
        if let onEncoderOutput {
            var outputs: [String: MLMultiArray] = [:]
            for name in encoderOutput.featureNames {
                if let value = encoderOutput.featureValue(for: name)?.multiArrayValue {
                    outputs[name] = value
                }
            }
            onEncoderOutput(outputs, range, plan.bufferStartFrame)
        }

        let emissions = try rnntDecoder.decode(
            encoded: encoded, frameRange: range, globalFrameOffset: plan.bufferStartFrame
        )
        accumulatedTokenIds.append(contentsOf: emissions.map(\.token))
        if let tokenizer = tokenizer {
            let secondsPerFrame = Double(config.frameSamples) / Double(config.sampleRate)
            for emission in emissions {
                guard let piece = tokenizer.piece(forId: emission.token) else { continue }
                let text = piece.replacingOccurrences(of: "\u{2581}", with: " ")
                let start = Double(emission.frame) * secondsPerFrame
                // RNNT tokens have no intrinsic duration — back-fill the previous
                // token's end to this token's start so durations reflect real gaps.
                if let last = pendingTokenTimings.indices.last, pendingTokenTimings[last].endTime > start {
                    let prev = pendingTokenTimings[last]
                    pendingTokenTimings[last] = TokenTiming(
                        token: prev.token, tokenId: prev.tokenId,
                        startTime: prev.startTime, endTime: max(prev.startTime, start),
                        confidence: prev.confidence
                    )
                }
                // Frontier token: provisional one-frame end until the next emission.
                let timing = TokenTiming(
                    token: text,
                    tokenId: emission.token,
                    startTime: start,
                    endTime: start + secondsPerFrame,
                    confidence: emission.prob
                )
                pendingTokenTimings.append(timing)
                if vocabularyBoosting != nil {
                    // The un-rescored tail lives in `vocabTimings` (its token
                    // texts ARE the tail transcript); same frontier back-fill.
                    if let last = vocabTimings.indices.last, vocabTimings[last].endTime > start {
                        let prev = vocabTimings[last]
                        vocabTimings[last] = TokenTiming(
                            token: prev.token, tokenId: prev.tokenId,
                            startTime: prev.startTime, endTime: max(prev.startTime, start),
                            confidence: prev.confidence
                        )
                    }
                    vocabTimings.append(timing)
                } else {
                    transcriptCache += text
                }
            }
        }
        processedChunks += 1

        if !emissions.isEmpty, let callback = partialCallback {
            callback(currentTranscript())
        }
    }

    private func currentTranscript() -> String {
        guard vocabularyBoosting != nil else {
            return transcriptCache.trimmingCharacters(in: .whitespaces)
        }
        return (rescoredTranscript + vocabTimings.map(\.token).joined())
            .trimmingCharacters(in: .whitespaces)
    }

    // MARK: - Segment Rescoring

    /// Rescore the un-rescored tail of the stream against CTC evidence.
    ///
    /// Non-final calls wait until `vocabSegmentSeconds` of audio has
    /// accumulated, then rescore up to the last word boundary, holding the
    /// frontier word back (it may still be growing). `force` (at `finish()`)
    /// rescores everything pending.
    private func maybeRescoreSegment(force: Bool) async {
        guard let boosting = vocabularyBoosting else { return }

        let sampleRate = Double(config.sampleRate)
        let segmentStartSeconds = Double(vocabAudioGlobalStart) / sampleRate

        // Silence guard: no pending tokens, so there is nothing to rescore —
        // cap the retained audio at one encoder window (future emissions can
        // only come from frames the windower has not consumed yet).
        if vocabTimings.isEmpty {
            let keep = config.windowSamples
            if vocabAudio.count > keep {
                dropVocabAudio(count: vocabAudio.count - keep)
            }
            return
        }

        if !force && vocabAudio.count < Int(vocabSegmentSeconds * sampleRate) { return }

        guard let cut = Self.vocabSegmentCut(timings: vocabTimings, force: force) else { return }

        let segmentTimings = Self.segmentLocalTimings(
            Array(vocabTimings[..<cut]), segmentStartSeconds: segmentStartSeconds
        )
        let segmentText = vocabTimings[..<cut].map(\.token).joined()

        var releasedText = segmentText
        // The rescorer reconstructs its output text from the word timings, so
        // every token of the segment must be represented: if any were dropped
        // for lacking retained audio (configure-mid-stream straddle), release
        // this one segment unscored rather than lose those words.
        if segmentTimings.count == cut,
            let rescored = await boosting.rescore(
                text: segmentText, tokenTimings: segmentTimings, audioSamples: vocabAudio
            )
        {
            releasedText = Self.releasedSegmentText(segmentText, rescored: rescored)
            pendingVocabReplacements.append(contentsOf: rescored.replacements.filter { $0.shouldReplace })
        }
        rescoredTranscript += releasedText
        vocabTimings.removeFirst(cut)

        // Release segment audio, keeping a pre-roll before the first held
        // token so the next CTC pass sees its word onset.
        if let firstKept = vocabTimings.first {
            let newStart = Int((firstKept.startTime - vocabPreRollSeconds) * sampleRate)
            if newStart > vocabAudioGlobalStart {
                dropVocabAudio(count: min(newStart - vocabAudioGlobalStart, vocabAudio.count))
            }
        } else {
            dropVocabAudio(count: vocabAudio.count)
        }

        if releasedText != segmentText, let callback = partialCallback {
            callback(currentTranscript())
        }
    }

    /// Text released for a rescored segment. A modified text is rebuilt by the rescorer as words joined by
    /// single spaces, without the segment's leading separator, so restore it to butt cleanly against the
    /// rescored prefix. An unmodified segment keeps its own text: the session then hands back the caller's text,
    /// separator included, and prefixing it again doubled the space (#967).
    static func releasedSegmentText(_ segmentText: String, rescored: VocabularyRescorer.RescoreOutput) -> String {
        guard rescored.wasModified else { return segmentText }
        return (segmentText.hasPrefix(" ") ? " " : "") + rescored.text
    }

    private func dropVocabAudio(count: Int) {
        guard count > 0 else { return }
        vocabAudio.removeFirst(count)
        vocabAudioGlobalStart += count
    }

    /// Word-boundary cut for a segment release: rescore `[0..<cut]`, hold
    /// `[cut...]`. Cutting only where a token starts a new word (leading
    /// space after `▁` substitution) guarantees a sub-word split across the
    /// segment edge can never be half-replaced. Non-final calls hold the
    /// frontier word back (it may still be growing), so a single pending
    /// word yields no cut. Pure, for testability.
    static func vocabSegmentCut(timings: [TokenTiming], force: Bool) -> Int? {
        guard !timings.isEmpty else { return nil }
        if force { return timings.count }
        guard let lastWordStart = timings.lastIndex(where: { $0.token.hasPrefix(" ") }),
            lastWordStart > 0
        else { return nil }
        return lastWordStart
    }

    /// Rebase global-clock timings onto the retained segment audio (t=0 at
    /// `segmentStartSeconds`). Tokens decoded before that point have no
    /// retained audio behind them and are dropped — they pass through
    /// unscored. Pure, for testability.
    static func segmentLocalTimings(
        _ timings: [TokenTiming], segmentStartSeconds: Double
    ) -> [TokenTiming] {
        timings.compactMap { timing in
            guard timing.startTime >= segmentStartSeconds else { return nil }
            return TokenTiming(
                token: timing.token, tokenId: timing.tokenId,
                startTime: timing.startTime - segmentStartSeconds,
                endTime: max(0, timing.endTime - segmentStartSeconds),
                confidence: timing.confidence
            )
        }
    }

    /// Drop audio that can no longer appear in any future window.
    private func trimSamples() {
        let keepFrom = windower.consumedSamples - config.windowSamples
        guard keepFrom > samplesGlobalStart else { return }
        let dropCount = keepFrom - samplesGlobalStart
        guard dropCount > 0, dropCount <= samples.count else { return }
        samples.removeFirst(dropCount)
        samplesGlobalStart = keepFrom
    }
}

// MARK: - StreamingAsrManager Conformance

extension StreamingUnifiedAsrManager: StreamingAsrManager {
    public var displayName: String {
        "\(config.family.displayName) (\(config.latencyMs)ms)"
    }

    public func loadModels() async throws {
        try await loadModels(to: nil, configuration: nil, progressHandler: nil)
    }

    public func setPartialTranscriptCallback(_ callback: @escaping @Sendable (String) -> Void) {
        self.partialCallback = callback
    }

    /// Register a hook that receives each encoder step's raw outputs (see
    /// `StreamingEncoderOutputCallback`). Pass nil to remove.
    ///
    /// Each step re-encodes a window with left and right context. `localFrames` indexes the
    /// time axis (axis 2) of `encoder` and covers only the frames that are new; the rest of the
    /// window up to `encoder_length` is context that other steps report, and frames past it are
    /// padding. Global frames restart at 0 after `reset()`.
    ///
    /// Runs synchronously on this actor before the window is decoded: copy what you need and
    /// return quickly.
    public func setEncoderOutputCallback(_ callback: StreamingEncoderOutputCallback?) {
        self.onEncoderOutput = callback
    }
}
