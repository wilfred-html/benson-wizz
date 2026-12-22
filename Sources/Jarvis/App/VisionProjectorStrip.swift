import Foundation

/// Makes a vision-only copy of the local click model's projector (`mmproj`). Kareem's file also carries an
/// audio encoder and an audio generator that Benson never uses; llama-server loads them anyway, which costs
/// about 0.7 GB of wired memory. The copy keeps the vision encoder and its projector byte for byte, marks the
/// audio parts as absent and drops their settings, so the model gives the same answers.
///
/// The format is GGUF v3: a header, key/value settings, tensor descriptions, then the tensor data, aligned.
public enum VisionProjectorStrip {
    public struct StripError: LocalizedError, Equatable {
        public let message: String
        public var errorDescription: String? { message }
    }

    /// Tensors of the audio encoder (`a.`) and of its projector (`mm.a.`).
    public static func isAudioTensor(_ name: String) -> Bool {
        name.hasPrefix("a.") || name.hasPrefix("mm.a.")
    }

    /// Settings that only describe the audio parts.
    public static func isAudioKey(_ key: String) -> Bool {
        key.hasPrefix("clip.audio.") || key.hasPrefix("clip.gen.audio.")
    }

    static let audioFlags: Set<String> = ["clip.has_audio_encoder", "clip.has_gen_audio_encoder"]

    // MARK: Parsing

    struct KeyValue {
        let key: String
        let type: UInt32
        /// The value's bytes as stored, without the type tag.
        var raw: Data
    }

    struct TensorInfo {
        let name: String
        let dims: [UInt64]
        let type: UInt32
        let offset: UInt64
    }

    struct Header {
        let version: UInt32
        let keyValues: [KeyValue]
        let tensors: [TensorInfo]
        let alignment: UInt64
        /// Where tensor data starts in the file.
        let dataStart: UInt64
    }

    private struct Reader {
        let data: Data
        var pos = 0

        mutating func bytes(_ n: Int) throws -> Data {
            guard n >= 0, pos + n <= data.count else { throw StripError(message: "The projector file is cut short.") }
            let out = data.subdata(in: (data.startIndex + pos)..<(data.startIndex + pos + n))
            pos += n
            return out
        }

        mutating func u32() throws -> UInt32 {
            let b = try bytes(4)
            return b.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }.littleEndian
        }

        mutating func u64() throws -> UInt64 {
            let b = try bytes(8)
            return b.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) }.littleEndian
        }

        mutating func string() throws -> String {
            let n = try u64()
            guard n < 1 << 20 else { throw StripError(message: "The projector file has a broken name.") }
            return String(decoding: try bytes(Int(n)), as: UTF8.self)
        }

        /// Raw bytes of one value of `type` (without the tag).
        mutating func value(_ type: UInt32, depth: Int = 0) throws -> Data {
            switch type {
            case 0, 1, 7: return try bytes(1)
            case 2, 3: return try bytes(2)
            case 4, 5, 6: return try bytes(4)
            case 10, 11, 12: return try bytes(8)
            case 8:
                let n = try u64()
                guard n < 1 << 24 else { throw StripError(message: "The projector file has a broken setting.") }
                var out = Data()
                out.append(le64(n))
                out.append(try bytes(Int(n)))
                return out
            case 9:
                guard depth < 4 else { throw StripError(message: "The projector file nests settings too deep.") }
                let elementType = try u32()
                let count = try u64()
                guard count < 1 << 24 else { throw StripError(message: "The projector file has a broken list.") }
                var out = Data()
                out.append(le32(elementType))
                out.append(le64(count))
                for _ in 0..<count { out.append(try value(elementType, depth: depth + 1)) }
                return out
            default:
                throw StripError(message: "The projector file has a setting of unknown type \(type).")
            }
        }
    }

    static func le32(_ v: UInt32) -> Data { withUnsafeBytes(of: v.littleEndian) { Data($0) } }
    static func le64(_ v: UInt64) -> Data { withUnsafeBytes(of: v.littleEndian) { Data($0) } }
    static func ggufString(_ s: String) -> Data {
        let utf8 = Data(s.utf8)
        return le64(UInt64(utf8.count)) + utf8
    }

    /// Reads the header from the first bytes of a GGUF file (`prefix` must cover it; 4 MB is plenty for an mmproj).
    static func parseHeader(_ prefix: Data) throws -> Header {
        var r = Reader(data: prefix)
        guard try r.bytes(4) == Data("GGUF".utf8) else { throw StripError(message: "Not a GGUF file.") }
        let version = try r.u32()
        guard version == 3 else { throw StripError(message: "Unsupported GGUF version \(version).") }
        let nTensors = try r.u64()
        let nKV = try r.u64()
        guard nTensors < 100_000, nKV < 10_000 else { throw StripError(message: "The projector file has a broken header.") }
        var kvs: [KeyValue] = []
        var alignment: UInt64 = 32
        for _ in 0..<nKV {
            let key = try r.string()
            let type = try r.u32()
            let raw = try r.value(type)
            if key == "general.alignment", type == 4 {
                alignment = UInt64(raw.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }.littleEndian)
            }
            kvs.append(KeyValue(key: key, type: type, raw: raw))
        }
        guard alignment > 0, alignment <= 4096 else { throw StripError(message: "The projector file has a broken alignment.") }
        var tensors: [TensorInfo] = []
        for _ in 0..<nTensors {
            let name = try r.string()
            let nDims = try r.u32()
            guard nDims <= 8 else { throw StripError(message: "The projector file has a broken tensor.") }
            var dims: [UInt64] = []
            for _ in 0..<nDims { dims.append(try r.u64()) }
            let type = try r.u32()
            let offset = try r.u64()
            tensors.append(TensorInfo(name: name, dims: dims, type: type, offset: offset))
        }
        let pos = UInt64(r.pos)
        let dataStart = pos + (alignment - pos % alignment) % alignment
        return Header(version: version, keyValues: kvs, tensors: tensors, alignment: alignment, dataStart: dataStart)
    }

    // MARK: Writing

    /// Writes the vision-only copy of `source` to `destination` (replacing it). Throws when the file is not
    /// an mmproj with audio parts, or is damaged.
    public static func write(from source: URL, to destination: URL) throws {
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        let fileSize = try input.seekToEnd()
        try input.seek(toOffset: 0)
        let prefix = try input.read(upToCount: Int(min(fileSize, 4 * 1024 * 1024))) ?? Data()
        let header = try parseHeader(prefix)
        guard header.keyValues.contains(where: { $0.key == "clip.has_vision_encoder" }),
              header.tensors.contains(where: { isAudioTensor($0.name) }) else {
            throw StripError(message: "The projector has no audio parts to remove.")
        }
        guard header.dataStart <= fileSize else { throw StripError(message: "The projector file is cut short.") }
        let dataLength = fileSize - header.dataStart
        let offsets = Array(Set(header.tensors.map(\.offset))).sorted()
        func size(of offset: UInt64) throws -> UInt64 {
            guard let i = offsets.firstIndex(of: offset) else { throw StripError(message: "The projector file has a broken tensor.") }
            let end = i + 1 < offsets.count ? offsets[i + 1] : dataLength
            guard end >= offset, end <= dataLength else { throw StripError(message: "The projector file has a broken tensor.") }
            return end - offset
        }

        // Settings: audio ones dropped, the two audio flags set to false.
        var kvs: [KeyValue] = []
        for var kv in header.keyValues where !isAudioKey(kv.key) {
            if audioFlags.contains(kv.key) {
                guard kv.type == 7 else { throw StripError(message: "The projector's \(kv.key) is not a yes/no setting.") }
                kv.raw = Data([0])
            }
            kvs.append(kv)
        }

        // Tensors kept in their original order, each with its data (and the padding after it) as stored.
        let keep = header.tensors.filter { !isAudioTensor($0.name) }
        var placed: [(info: TensorInfo, newOffset: UInt64, pad: UInt64, length: UInt64)] = []
        var cursor: UInt64 = 0
        for t in keep {
            let length = try size(of: t.offset)
            let pad = (header.alignment - cursor % header.alignment) % header.alignment
            cursor += pad
            placed.append((t, cursor, pad, length))
            cursor += length
        }

        var head = Data("GGUF".utf8)
        head.append(le32(header.version))
        head.append(le64(UInt64(placed.count)))
        head.append(le64(UInt64(kvs.count)))
        for kv in kvs {
            head.append(ggufString(kv.key))
            head.append(le32(kv.type))
            head.append(kv.raw)
        }
        for p in placed {
            head.append(ggufString(p.info.name))
            head.append(le32(UInt32(p.info.dims.count)))
            for d in p.info.dims { head.append(le64(d)) }
            head.append(le32(p.info.type))
            head.append(le64(p.newOffset))
        }
        let headPad = (header.alignment - UInt64(head.count) % header.alignment) % header.alignment
        head.append(Data(count: Int(headPad)))

        let fm = FileManager.default
        try? fm.removeItem(at: destination)
        guard fm.createFile(atPath: destination.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw StripError(message: "Could not write the vision-only projector.")
        }
        let output = try FileHandle(forWritingTo: destination)
        defer { try? output.close() }
        try output.write(contentsOf: head)
        let chunk: UInt64 = 4 * 1024 * 1024
        for p in placed {
            if p.pad > 0 { try output.write(contentsOf: Data(count: Int(p.pad))) }
            try input.seek(toOffset: header.dataStart + p.info.offset)
            var left = p.length
            while left > 0 {
                let n = Int(min(left, chunk))
                let bytes: Data = try autoreleasepool { try input.read(upToCount: n) ?? Data() }
                guard bytes.count == n else { throw StripError(message: "The projector file is cut short.") }
                try output.write(contentsOf: bytes)
                left -= UInt64(n)
            }
        }
        try output.synchronize()
    }
}
