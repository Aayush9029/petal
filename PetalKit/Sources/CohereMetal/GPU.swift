import Foundation
import Metal

/// The Metal device, the compiled kernels, and a cache of pipelines keyed by kernel name and function constants.
public final class GPU {
    public let device: MTLDevice
    public let queue: MTLCommandQueue
    let library: MTLLibrary
    private var pipelines: [String: MTLComputePipelineState] = [:]

    public init() throws {
        // The kernels use Metal 4's tensor ops (MetalPerformancePrimitives).
        guard #available(macOS 26, *) else { throw EngineError.needsMacOS26 }
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
            throw EngineError.noGPU
        }
        self.device = device
        self.queue = queue
        guard let url = Bundle.module.url(forResource: "Kernels", withExtension: "metal") else {
            throw EngineError.missingKernels
        }
        let options = MTLCompileOptions()
        options.languageVersion = .version4_0
        options.mathMode = .fast
        library = try device.makeLibrary(source: String(contentsOf: url, encoding: .utf8), options: options)
    }

    /// A pipeline for `name`, specialised by integer and boolean function constants (index -> value).
    func pipeline(_ name: String, ints: [Int: Int32] = [:], bools: [Int: Bool] = [:]) throws -> MTLComputePipelineState {
        let key = name + ints.sorted { $0.key < $1.key }.map { "|i\($0.key)=\($0.value)" }.joined()
            + bools.sorted { $0.key < $1.key }.map { "|b\($0.key)=\($0.value)" }.joined()
        if let cached = pipelines[key] { return cached }
        let constants = MTLFunctionConstantValues()
        for (index, value) in ints {
            var v = value
            constants.setConstantValue(&v, type: .int, index: index)
        }
        for (index, value) in bools {
            var v = value
            constants.setConstantValue(&v, type: .bool, index: index)
        }
        let function = try library.makeFunction(name: name, constantValues: constants)
        let state = try device.makeComputePipelineState(function: function)
        pipelines[key] = state
        return state
    }

    func buffer(bytes count: Int) -> MTLBuffer {
        device.makeBuffer(length: max(count, 16), options: .storageModeShared)!
    }
}

public enum EngineError: LocalizedError {
    case noGPU, needsMacOS26, missingKernels, missingModel(String), badModel(String)

    public var errorDescription: String? {
        switch self {
        case .noGPU: "No Metal GPU"
        case .needsMacOS26: "Cohere on Metal needs macOS 26 or later"
        case .missingKernels: "Kernels.metal is missing from the bundle"
        case let .missingModel(path): "No exported model at \(path) (run tools/export.py)"
        case let .badModel(why): "Exported model is not usable: \(why)"
        }
    }
}
