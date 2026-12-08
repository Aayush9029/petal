import Foundation
import Metal

/// The exported model (tools/export.py): weights mapped straight from disk into one GPU buffer, plus the config.
public final class Model {
    public struct Config: Decodable {
        struct Mel: Decodable {
            let n_fft, hop, win, bins: Int
            let preemphasis, log_guard, norm_eps, max_clip_s, overlap_s: Double
            let min_energy_window: Int
        }
        struct Encoder: Decodable {
            let layers, dim, heads, ffn, conv_kernel: Int
            let eps, rope_theta: Double
        }
        struct Decoder: Decodable {
            let layers, dim, heads, kv_heads, head_dim, ffn, vocab, max_positions: Int
            let eps, rope_theta: Double
        }
        public let model: String
        let mel: Mel
        let encoder: Encoder
        let decoder: Decoder
        let eos: Int
        let max_length: Int
        let prompts: [String: [Int]]
    }

    struct Entry: Decodable {
        let offset: Int
        let shape: [Int]
        let dtype: String
    }

    private struct Index: Decodable {
        let config: Config
        let tensors: [String: Entry]
    }

    public let config: Config
    let buffer: MTLBuffer
    let entries: [String: Entry]
    private let mapping: UnsafeMutableRawPointer
    private let mappedLength: Int
    public let folder: URL

    public static var defaultFolder: URL {
        if let env = ProcessInfo.processInfo.environment["COHERE_METAL_DIR"], !env.isEmpty {
            return URL(fileURLWithPath: env, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".cache/cohere-metal/nano", isDirectory: true)
    }

    public init(device: MTLDevice, folder: URL = Model.defaultFolder) throws {
        self.folder = folder
        let indexURL = folder.appendingPathComponent("index.json")
        let weightsURL = folder.appendingPathComponent("weights.bin")
        guard FileManager.default.fileExists(atPath: indexURL.path) else { throw EngineError.missingModel(folder.path) }
        let index = try JSONDecoder().decode(Index.self, from: Data(contentsOf: indexURL))
        config = index.config
        entries = index.tensors

        let fd = open(weightsURL.path, O_RDONLY)
        guard fd >= 0 else { throw EngineError.missingModel(weightsURL.path) }
        defer { close(fd) }
        var info = stat()
        fstat(fd, &info)
        let length = Int(info.st_size)
        guard length % Int(getpagesize()) == 0 else { throw EngineError.badModel("weights.bin is not page-aligned in size") }
        guard let pointer = mmap(nil, length, PROT_READ, MAP_PRIVATE, fd, 0), pointer != MAP_FAILED else {
            throw EngineError.badModel("mmap failed")
        }
        mapping = pointer
        mappedLength = length
        guard let buffer = device.makeBuffer(bytesNoCopy: pointer, length: length, options: .storageModeShared, deallocator: nil)
        else { throw EngineError.badModel("could not wrap weights in a GPU buffer") }
        self.buffer = buffer
    }

    deinit { munmap(mapping, mappedLength) }

    /// Byte offset of a tensor inside `buffer`.
    func offset(_ name: String) -> Int {
        guard let entry = entries[name] else { fatalError("missing tensor \(name)") }
        return entry.offset
    }

    /// A tensor's fp32 values, read on the CPU (mel tables and the like).
    func floats(_ name: String) -> [Float] {
        guard let entry = entries[name], entry.dtype == "f32" else { fatalError("\(name) is not fp32") }
        let count = entry.shape.reduce(1, *)
        let base = buffer.contents().advanced(by: entry.offset).assumingMemoryBound(to: Float.self)
        return Array(UnsafeBufferPointer(start: base, count: count))
    }
}
