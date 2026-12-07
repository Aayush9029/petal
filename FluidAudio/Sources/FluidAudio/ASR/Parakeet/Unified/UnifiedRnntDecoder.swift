import Accelerate
import CoreML
import Foundation

/// Greedy RNNT decode loop for Parakeet Unified 0.6B and Nemotron Unified 0.6B.
///
/// Uses the native Accelerate/BLAS `NativeParakeetDecoder` + `NativeParakeetJoint` path
/// when available (batch-projecting all encoder frames once via `cblas_sgemm` and using
/// speculative multi-frame batching for blank skipping), with automatic fallback to CoreML
/// `MLModel` execution.
final class UnifiedRnntDecoder {
    struct Emission {
        /// Emitted (non-blank) token id.
        let token: Int
        /// Encoder frame the token was emitted at, offset by the caller's
        /// global frame base.
        let frame: Int
        /// Softmax probability of the emitted token.
        let prob: Float
    }

    private let config: UnifiedConfig

    // MARK: Native Accelerate/BLAS path
    private let nativeDecoder: NativeParakeetDecoder?
    private let nativeJoint: NativeParakeetJoint?
    private var nativeState: NativeParakeetDecoder.State?
    private var nativePendingState: NativeParakeetDecoder.State?
    private let nativeDecScratch: NativeParakeetDecoder.Scratch?
    private let nativeJointWorkspace: NativeParakeetJoint.Workspace?
    private var nativeDecProjReady: Bool = false

    // MARK: CoreML fallback path
    private let decoderModel: MLModel?
    private let jointDecisionModel: MLModel?
    private var hState: MLMultiArray?
    private var cState: MLMultiArray?
    private var lastToken: Int32
    private let targets: MLMultiArray?
    private let targetLength: MLMultiArray?
    private let workH: MLMultiArray?
    private let workC: MLMultiArray?
    private var encoderStep: MLMultiArray?
    private let decoderOptions: MLPredictionOptions?
    private let jointOptions: MLPredictionOptions?

    /// Native Accelerate/BLAS initializer (zero CoreML calls in decode loop).
    init(
        nativeDecoder: NativeParakeetDecoder,
        nativeJoint: NativeParakeetJoint,
        config: UnifiedConfig
    ) {
        self.config = config
        self.nativeDecoder = nativeDecoder
        self.nativeJoint = nativeJoint
        self.nativeState = nativeDecoder.makeState()
        self.nativePendingState = nativeDecoder.makeState()
        self.nativeDecScratch = nativeDecoder.makeScratch()
        self.nativeJointWorkspace = nativeJoint.makeWorkspace(batchSize: 1)
        self.nativeDecProjReady = false
        self.lastToken = Int32(config.blankIdx)

        self.decoderModel = nil
        self.jointDecisionModel = nil
        self.hState = nil
        self.cState = nil
        self.targets = nil
        self.targetLength = nil
        self.workH = nil
        self.workC = nil
        self.encoderStep = nil
        self.decoderOptions = nil
        self.jointOptions = nil
    }

    /// CoreML fallback initializer.
    init(decoderModel: MLModel, jointDecisionModel: MLModel, config: UnifiedConfig) throws {
        self.config = config
        self.nativeDecoder = nil
        self.nativeJoint = nil
        self.nativeState = nil
        self.nativePendingState = nil
        self.nativeDecScratch = nil
        self.nativeJointWorkspace = nil
        self.nativeDecProjReady = false

        self.decoderModel = decoderModel
        self.jointDecisionModel = jointDecisionModel
        self.hState = try Self.zeroState(config: config)
        self.cState = try Self.zeroState(config: config)
        self.lastToken = Int32(config.blankIdx)

        self.targets = try MLMultiArray(shape: [1, 1], dataType: .int32)
        self.targetLength = try MLMultiArray(shape: [1], dataType: .int32)
        targetLength?[0] = 1
        self.workH = try Self.zeroState(config: config)
        self.workC = try Self.zeroState(config: config)
        let decOpts = MLPredictionOptions()
        decOpts.outputBackings = try Self.outputBuffers(for: decoderModel)
        let jntOpts = MLPredictionOptions()
        jntOpts.outputBackings = try Self.outputBuffers(for: jointDecisionModel)
        self.decoderOptions = decOpts
        self.jointOptions = jntOpts
    }

    private static func outputBuffers(for model: MLModel) throws -> [String: MLMultiArray] {
        var buffers: [String: MLMultiArray] = [:]
        for (name, description) in model.modelDescription.outputDescriptionsByName {
            guard let constraint = description.multiArrayConstraint, !constraint.shape.isEmpty else { continue }
            buffers[name] = try MLMultiArray(shape: constraint.shape, dataType: constraint.dataType)
        }
        return buffers
    }

    private static func zeroState(config: UnifiedConfig) throws -> MLMultiArray {
        let state = try MLMultiArray(
            shape: [NSNumber(value: config.decoderLayers), 1, NSNumber(value: config.decoderHidden)],
            dataType: .float32
        )
        state.reset(to: 0)
        return state
    }

    func reset() throws {
        lastToken = Int32(config.blankIdx)
        if nativeDecoder != nil {
            nativeState?.reset()
            nativePendingState?.reset()
            nativeDecProjReady = false
        } else {
            hState = try Self.zeroState(config: config)
            cState = try Self.zeroState(config: config)
        }
    }

    /// Greedy RNNT over encoder frames `frameRange` of `encoded` [1, D, T].
    /// Emitted frames are reported as `globalFrameOffset + t`.
    func decode(
        encoded: MLMultiArray,
        frameRange: Range<Int>,
        globalFrameOffset: Int = 0
    ) throws -> [Emission] {
        guard !frameRange.isEmpty else { return [] }
        if let nativeDecoder, let nativeJoint, let decScratch = nativeDecScratch,
            let jointWS = nativeJointWorkspace, nativeState != nil, nativePendingState != nil
        {
            return try decodeNative(
                encoded: encoded,
                frameRange: frameRange,
                globalFrameOffset: globalFrameOffset,
                decoder: nativeDecoder,
                joint: nativeJoint,
                decScratch: decScratch,
                jointWS: jointWS
            )
        }
        return try decodeCoreML(encoded: encoded, frameRange: frameRange, globalFrameOffset: globalFrameOffset)
    }

    // MARK: - Native Accelerate/BLAS Decode Loop

    private func decodeNative(
        encoded: MLMultiArray,
        frameRange: Range<Int>,
        globalFrameOffset: Int,
        decoder: NativeParakeetDecoder,
        joint: NativeParakeetJoint,
        decScratch: NativeParakeetDecoder.Scratch,
        jointWS: NativeParakeetJoint.Workspace
    ) throws -> [Emission] {
        guard joint.projectEncoder(encoded: encoded, frameRange: frameRange, workspace: jointWS) else {
            throw ASRError.processingFailed("Native unified joint could not project encoder output")
        }

        let blankId = config.blankIdx
        let maxSymbols = config.maxSymbolsPerFrame
        let frameCount = frameRange.count
        let baseFrame = globalFrameOffset + frameRange.lowerBound

        // Prime cached decoder projection once (reused seamlessly across consecutive windows).
        if !nativeDecProjReady {
            var pending = nativeState!
            decoder.step(token: Int(lastToken), state: &pending, scratch: decScratch)
            nativePendingState = pending
            joint.projectDecoder(decScratch.output, workspace: jointWS)
            nativeDecProjReady = true
        }

        var emissions: [Emission] = []
        var idx = 0

        while idx < frameCount {
            let batch = min(jointWS.batchSize, frameCount - idx)
            joint.computeLogitsBatch(projStartIndex: idx, count: batch, workspace: jointWS)

            var b = 0
            while b < batch {
                let dec = joint.decision(
                    atSlot: b,
                    batchCount: batch,
                    blankId: blankId,
                    needsTopK: false,
                    workspace: jointWS
                )

                if dec.token == blankId {
                    idx += 1
                    b += 1
                    continue
                }

                // Non-blank emitted at frame `idx`: accept pending LSTM state & step with new token.
                emissions.append(Emission(token: dec.token, frame: baseFrame + idx, prob: dec.probability))
                lastToken = Int32(dec.token)
                nativeState = nativePendingState
                var nextPending = nativeState!
                decoder.step(token: dec.token, state: &nextPending, scratch: decScratch)
                nativePendingState = nextPending
                joint.projectDecoder(decScratch.output, workspace: jointWS)

                // Continue emitting additional symbols at the same frame `idx` until blank or cap.
                var symbolsAtFrame = 1
                while symbolsAtFrame < maxSymbols {
                    joint.computeLogitsBatch(projStartIndex: idx, count: 1, workspace: jointWS)
                    let inner = joint.decision(
                        atSlot: 0,
                        batchCount: 1,
                        blankId: blankId,
                        needsTopK: false,
                        workspace: jointWS
                    )
                    if inner.token == blankId {
                        break
                    }
                    emissions.append(Emission(token: inner.token, frame: baseFrame + idx, prob: inner.probability))
                    lastToken = Int32(inner.token)
                    nativeState = nativePendingState
                    var innerPending = nativeState!
                    decoder.step(token: inner.token, state: &innerPending, scratch: decScratch)
                    nativePendingState = innerPending
                    joint.projectDecoder(decScratch.output, workspace: jointWS)
                    symbolsAtFrame += 1
                }

                // Advance past `idx` and recompute speculative batch with the updated `decProj`.
                idx += 1
                break
            }
        }

        return emissions
    }

    // MARK: - CoreML Fallback Decode Loop

    private func decodeCoreML(
        encoded: MLMultiArray,
        frameRange: Range<Int>,
        globalFrameOffset: Int
    ) throws -> [Emission] {
        guard let hState, let cState, let workH, let workC,
            let jointDecisionModel, let jointOptions
        else {
            throw ASRError.notInitialized
        }

        var currentToken = lastToken
        try Self.copy(hState, into: workH)
        try Self.copy(cState, into: workC)
        var emissions: [Emission] = []

        var decoderStep = try runDecoder(token: currentToken)

        for t in frameRange {
            let encStep = try extractEncoderStep(from: encoded, timeIndex: t)

            for _ in 0..<config.maxSymbolsPerFrame {
                let jointOutput = try jointDecisionModel.prediction(
                    from: UnifiedJointDecisionFeatureProvider(
                        encoderStep: encStep,
                        decoderStep: decoderStep.output
                    ),
                    options: jointOptions
                )
                guard let tokenArray = jointOutput.featureValue(for: "token_id")?.multiArrayValue else {
                    throw ASRError.processingFailed("Unified joint decision missing token_id")
                }
                let tokenId = Self.firstInt32(of: tokenArray)

                if tokenId == Int32(config.blankIdx) {
                    break
                }
                let prob = jointOutput.featureValue(for: "token_prob")?.multiArrayValue.map(Self.firstFloat) ?? 0
                emissions.append(
                    Emission(token: Int(tokenId), frame: globalFrameOffset + t, prob: prob)
                )
                currentToken = tokenId
                try Self.copy(decoderStep.h, into: workH)
                try Self.copy(decoderStep.c, into: workC)
                decoderStep = try runDecoder(token: currentToken)
            }
        }

        lastToken = currentToken
        try Self.copy(workH, into: hState)
        try Self.copy(workC, into: cState)
        return emissions
    }

    private struct DecoderStep {
        let output: MLMultiArray
        let h: MLMultiArray
        let c: MLMultiArray
    }

    private func runDecoder(token: Int32) throws -> DecoderStep {
        guard let targets, let targetLength, let workH, let workC,
            let decoderModel, let decoderOptions
        else {
            throw ASRError.notInitialized
        }
        targets.dataPointer.bindMemory(to: Int32.self, capacity: 1)[0] = token

        let output = try decoderModel.prediction(
            from: UnifiedDecoderFeatureProvider(
                targets: targets,
                targetLength: targetLength,
                hIn: workH,
                cIn: workC
            ),
            options: decoderOptions
        )
        guard let decoderOut = output.featureValue(for: "decoder")?.multiArrayValue,
            let hOut = output.featureValue(for: "h_out")?.multiArrayValue,
            let cOut = output.featureValue(for: "c_out")?.multiArrayValue
        else {
            throw ASRError.processingFailed("Unified decoder failed")
        }
        return DecoderStep(output: decoderOut, h: hOut, c: cOut)
    }

    private static func copy(_ source: MLMultiArray, into destination: MLMultiArray) throws {
        guard source !== destination else { return }
        guard source.dataType == .float32, destination.dataType == .float32,
            source.shape == destination.shape
        else {
            throw ASRError.processingFailed("Unified decoder state has an unexpected layout")
        }
        let count = source.count
        let to = destination.dataPointer.bindMemory(to: Float.self, capacity: count)
        if source.isContiguous && destination.isContiguous {
            to.update(from: source.dataPointer.bindMemory(to: Float.self, capacity: count), count: count)
            return
        }
        let shape = source.shape.map(\.intValue)
        let sourceStrides = source.strides.map(\.intValue)
        let destinationStrides = destination.strides.map(\.intValue)
        let from = source.dataPointer.bindMemory(to: Float.self, capacity: 1)
        var index = [Int](repeating: 0, count: shape.count)
        for _ in 0..<count {
            var sourceOffset = 0
            var destinationOffset = 0
            for axis in 0..<shape.count {
                sourceOffset += index[axis] * sourceStrides[axis]
                destinationOffset += index[axis] * destinationStrides[axis]
            }
            to[destinationOffset] = from[sourceOffset]
            var axis = shape.count - 1
            while axis >= 0 {
                index[axis] += 1
                if index[axis] < shape[axis] { break }
                index[axis] = 0
                axis -= 1
            }
        }
    }

    private static func firstInt32(of array: MLMultiArray) -> Int32 {
        array.dataType == .int32 ? array.dataPointer.load(as: Int32.self) : array[0].int32Value
    }

    private static func firstFloat(of array: MLMultiArray) -> Float {
        array.dataType == .float32 ? array.dataPointer.load(as: Float.self) : array[0].floatValue
    }

    private func extractEncoderStep(from encoded: MLMultiArray, timeIndex: Int) throws -> MLMultiArray {
        let dim = encoded.shape[1].intValue
        let step: MLMultiArray
        if let reused = encoderStep, reused.count == dim {
            step = reused
        } else {
            step = try MLMultiArray(shape: [1, NSNumber(value: dim), 1], dataType: .float32)
            encoderStep = step
        }

        let srcPtr = encoded.dataPointer.bindMemory(to: Float.self, capacity: encoded.count)
        let dstPtr = step.dataPointer.bindMemory(to: Float.self, capacity: step.count)
        let stride1 = encoded.strides[1].intValue
        let stride2 = encoded.strides[2].intValue
        cblas_scopy(Int32(dim), srcPtr + timeIndex * stride2, Int32(stride1), dstPtr, 1)
        return step
    }
}

extension MLMultiArray {
    fileprivate var isContiguous: Bool {
        var expected = 1
        for axis in (0..<shape.count).reversed() {
            if shape[axis].intValue > 1 && strides[axis].intValue != expected { return false }
            expected *= shape[axis].intValue
        }
        return true
    }
}
