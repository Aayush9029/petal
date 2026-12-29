#if arch(arm64)
import CryptoKit
import Darwin
import Foundation
import zlib

final class TZFFile {
    enum Payload {
        case floats(offset: Int)
        case quantized(bits: Int, group: Int, row: Int, codes: Int, scales: Int, half: Bool)
    }

    struct Entry {
        let dims: [Int]
        let payload: Payload
    }

    let pack: TinyASRPack
    let ownedLetters: [String]
    let data: Data
    let cfg: [String: Int]
    let pieces: [String]
    private let tensors: [String: Entry]

    init(folder: URL, pack: TinyASRPack = .enRuUk) throws {
        let size: Int
        let checksum: String
        switch pack {
        case .enRuUk:
            size = 38_257_705
            checksum = "78ab8bfdf294829dcc804ec9403283bb9ce4e69483ea59812c49ea5934b7ee69"
        case .enEsItPt:
            size = 36_923_569
            checksum = "93d31b5893148bc52012611ad0075fd84d1b51eee5b32bac8fca39fa1c8afdf3"
        case .coreML:
            throw TinyASRError.invalidModel("model format")
        }
        self.pack = pack
        let url = folder.appending(path: pack.archive)
        let data = try autoreleasepool {
            try Self.unpack(Data(contentsOf: url, options: .mappedIfSafe), size: size)
        }
        self.data = data

        // Verify the complete TZF3 file before using any of its sizes, tensor names or offsets.
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        guard digest == checksum else { throw TinyASRError.invalidModel("Telegram checkpoint") }

        var cursor = 4
        func read<T: FixedWidthInteger>(_ type: T.Type) -> Int {
            defer { cursor += MemoryLayout<T>.size }
            return data.withUnsafeBytes { Int(T(littleEndian: $0.loadUnaligned(fromByteOffset: cursor, as: type))) }
        }
        func string() -> String {
            let count = read(UInt16.self)
            defer { cursor += count }
            return String(decoding: data[cursor..<(cursor + count)], as: UTF8.self)
        }
        func block(_ length: Int) -> Int {
            let start = (cursor + 3) & ~3
            cursor = start + length
            return start
        }

        var config = [String: Int]()
        for _ in 0..<read(UInt32.self) {
            let key = string()
            config[key] = read(Int32.self)
        }
        cfg = config
        var text = [String: String]()
        for _ in 0..<read(UInt32.self) {
            let key = string()
            text[key] = string()
        }
        ownedLetters = pack.languages.indices.map { text["lang.\($0).own"] ?? "" }
        guard pack.languages.enumerated().allSatisfy({ text["lang.\($0.offset)"] == $0.element }) else {
            throw TinyASRError.invalidModel("languages")
        }

        var entries = [String: Entry]()
        for _ in 0..<read(UInt32.self) {
            let name = string()
            let quantized = read(UInt8.self) == 1
            let dims = (0..<read(UInt8.self)).map { _ in read(UInt32.self) }
            let count = dims.reduce(1, *)
            let payload: Payload
            if quantized {
                let bits = read(UInt8.self)
                let group = read(UInt32.self)
                let half = read(UInt8.self) == 1
                let row = ((count / dims[0] + group - 1) / group) * group
                let total = dims[0] * row
                let codes = block(total * bits / 8)
                let scales = block(total / group * (half ? 2 : 4))
                payload = .quantized(bits: bits, group: group, row: row, codes: codes, scales: scales, half: half)
            } else {
                payload = .floats(offset: block(count * 4))
            }
            entries[name] = Entry(dims: dims, payload: payload)
        }
        tensors = entries
        pieces = (0..<read(UInt32.self)).map { _ in string() }
        guard pieces.count == 32 + 1_024 * pack.languages.count, pieces.first == "<blk>" else {
            throw TinyASRError.invalidModel("vocabulary")
        }
    }

    private static func unpack(_ source: Data, size: Int) throws -> Data {
        guard !source.isEmpty, source.count <= size else { throw TinyASRError.invalidModel("archive") }
        var stream = z_stream()
        guard inflateInit2_(&stream, MAX_WBITS + 16, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
            throw TinyASRError.invalidModel("archive")
        }
        defer { inflateEnd(&stream) }
        // Release the whole inflated checkpoint as soon as the encoder and decoder have taken their weights.
        guard let bytes = mmap(nil, size, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0), bytes != MAP_FAILED else {
            throw TinyASRError.invalidModel("archive buffer")
        }
        var output = Data(bytesNoCopy: bytes, count: size, deallocator: .unmap)
        let status = output.withUnsafeMutableBytes { destination in
            source.withUnsafeBytes { bytes in
                stream.next_in = UnsafeMutablePointer(mutating: bytes.bindMemory(to: Bytef.self).baseAddress)
                stream.avail_in = uInt(bytes.count)
                stream.next_out = destination.bindMemory(to: Bytef.self).baseAddress
                stream.avail_out = uInt(destination.count)
                return inflate(&stream, Z_FINISH)
            }
        }
        guard status == Z_STREAM_END, stream.total_out == size, stream.avail_in == 0 else {
            throw TinyASRError.invalidModel("archive")
        }
        return output
    }

    func dimension(_ name: String) throws -> Int {
        guard let value = cfg[name], value > 0 else { throw TinyASRError.invalidModel("encoder dimensions") }
        return value
    }

    func entry(_ name: String) -> Entry { tensors[name]! }

    func nativeQ4(_ name: String) -> (codes: Range<Int>, scales: Range<Int>)? {
        let tensor = entry(name)
        guard case let .quantized(bits, group, row, codes, scales, half) = tensor.payload,
            bits == 4, group == 64, half, row == tensor.dims.dropFirst().reduce(1, *),
            row.isMultiple(of: 64), tensor.dims[0].isMultiple(of: 16)
        else { return nil }
        let count = tensor.dims[0] * row
        guard count <= 2_048 * 512 else { return nil }
        return (codes..<(codes + count / 2), scales..<(scales + count / 32))
    }

    func f32(_ name: String) -> [Float] { values(name) }
    func f16(_ name: String) -> [Float16] { values(name) }

    private func values<T: BinaryFloatingPoint>(_ name: String) -> [T] {
        let tensor = entry(name)
        let count = tensor.dims.reduce(1, *)
        return data.withUnsafeBytes { bytes in
            let base = bytes.baseAddress!
            switch tensor.payload {
            case let .floats(offset):
                let pointer = base.advanced(by: offset).assumingMemoryBound(to: Float.self)
                return UnsafeBufferPointer(start: pointer, count: count).map(T.init)
            case let .quantized(bits, group, row, codes, scales, half):
                let raw = base.advanced(by: codes).assumingMemoryBound(to: UInt8.self)
                let scale = base.advanced(by: scales)
                let columns = count / tensor.dims[0]
                var out = [T](repeating: 0, count: count)
                for r in 0..<tensor.dims[0] {
                    for c in stride(from: 0, to: columns, by: group) {
                        let index = (r * row + c) / group
                        let factor =
                            half
                            ? Float(scale.assumingMemoryBound(to: Float16.self)[index])
                            : scale.assumingMemoryBound(to: Float.self)[index]
                        for j in c..<min(c + group, columns) {
                            let k = r * row + j
                            let code: Int
                            if bits == 8 {
                                code = Int(Int8(bitPattern: raw[k]))
                            } else {
                                let byte = raw[k / 2]
                                code = Int(k.isMultiple(of: 2) ? byte & 15 : byte >> 4) - 8
                            }
                            out[r * columns + j] = T(Float(code) * factor)
                        }
                    }
                }
                return out
            }
        }
    }
}
#endif
