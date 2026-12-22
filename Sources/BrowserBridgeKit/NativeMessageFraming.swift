import Foundation

/// Chrome's native messaging framing: each message is UTF-8 JSON preceded by its length as a 32-bit
/// unsigned integer in native byte order (little-endian on every Mac). The host forwards frames to the
/// app unchanged over the local socket, so the same framing is used on both legs.
public enum NativeMessageFraming {
    /// The browser refuses messages from a host above 1 MB.
    public static let maxToBrowser = 1024 * 1024
    /// The browser sends at most 64 MiB; Benson's requests and answers stay far below this.
    public static let maxFromBrowser = 64 * 1024 * 1024

    public enum FramingError: Error, Equatable {
        case tooLarge(Int)
        case truncated
        case writeFailed(Int32)
        case readFailed(Int32)
    }

    /// Length prefix plus payload.
    public static func frame(_ payload: Data) -> Data {
        var length = UInt32(payload.count).littleEndian
        var out = Data(bytes: &length, count: 4)
        out.append(payload)
        return out
    }

    public static func length(fromHeader header: Data) -> Int {
        precondition(header.count >= 4)
        let b = [UInt8](header.prefix(4))
        return Int(UInt32(b[0]) | (UInt32(b[1]) << 8) | (UInt32(b[2]) << 16) | (UInt32(b[3]) << 24))
    }
}

/// Splits a byte stream into frames as it arrives.
public struct FrameDecoder {
    private var buffer = Data()
    public let maxFrameBytes: Int

    public init(maxFrameBytes: Int = NativeMessageFraming.maxFromBrowser) {
        self.maxFrameBytes = maxFrameBytes
    }

    /// Bytes waiting for the rest of their frame.
    public var pendingBytes: Int { buffer.count }

    /// Adds bytes and returns every complete frame's payload, in order.
    public mutating func append(_ data: Data) throws -> [Data] {
        buffer.append(data)
        var frames: [Data] = []
        while buffer.count >= 4 {
            let length = NativeMessageFraming.length(fromHeader: buffer.prefix(4))
            guard length <= maxFrameBytes else {
                throw NativeMessageFraming.FramingError.tooLarge(length)
            }
            guard buffer.count >= 4 + length else { break }
            let start = buffer.startIndex + 4
            frames.append(Data(buffer[start..<(start + length)]))
            buffer = Data(buffer[(start + length)...])
        }
        return frames
    }
}

/// Blocking frame reads and writes on a file descriptor (a pipe or a socket).
public enum FramedIO {
    /// Reads exactly `count` bytes. Returns nil at end of file before the first byte.
    static func readExactly(fd: Int32, count: Int) throws -> Data? {
        var out = Data(count: count)
        var read = 0
        while read < count {
            let n = out.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.read(fd, base.advanced(by: read), count - read)
            }
            if n == 0 {
                if read == 0 { return nil }
                throw NativeMessageFraming.FramingError.truncated
            }
            if n < 0 {
                if errno == EINTR { continue }
                throw NativeMessageFraming.FramingError.readFailed(errno)
            }
            read += n
        }
        return out
    }

    /// The next frame's payload, or nil when the other side closed cleanly.
    public static func readFrame(fd: Int32, maxBytes: Int) throws -> Data? {
        guard let header = try readExactly(fd: fd, count: 4) else { return nil }
        let length = NativeMessageFraming.length(fromHeader: header)
        guard length <= maxBytes else { throw NativeMessageFraming.FramingError.tooLarge(length) }
        if length == 0 { return Data() }
        guard let payload = try readExactly(fd: fd, count: length) else {
            throw NativeMessageFraming.FramingError.truncated
        }
        return payload
    }

    /// Writes all of `data`, retrying short writes.
    public static func writeAll(fd: Int32, _ data: Data) throws {
        var written = 0
        while written < data.count {
            let n = data.withUnsafeBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.write(fd, base.advanced(by: written), data.count - written)
            }
            if n < 0 {
                if errno == EINTR { continue }
                throw NativeMessageFraming.FramingError.writeFailed(errno)
            }
            written += n
        }
    }

    public static func writeFrame(fd: Int32, _ payload: Data, maxBytes: Int) throws {
        guard payload.count <= maxBytes else { throw NativeMessageFraming.FramingError.tooLarge(payload.count) }
        try writeAll(fd: fd, NativeMessageFraming.frame(payload))
    }
}
