import Compression
import Foundation

/// The body encodings the proxy can open, scan and close again: `gzip` and `deflate` (zlib-wrapped, or raw as some
/// clients send it). Anything else is opaque to the placeholder scan.
enum EgressContentCoding {
    enum Failure: Error, Equatable { case malformed, tooLarge }

    static func canDecode(_ encoding: String) -> Bool {
        ["identity", "gzip", "x-gzip", "deflate"].contains(encoding)
    }

    static func decode(_ data: Data, encoding: String, limit: Int) throws -> Data {
        switch encoding {
        case "identity": return data
        case "gzip", "x-gzip": return try gunzip(data, limit: limit)
        case "deflate":
            if let unwrapped = zlibPayload(data) { return try inflate(unwrapped, limit: limit) }
            return try inflate(data, limit: limit)
        default: throw Failure.malformed
        }
    }

    static func encode(_ data: Data, encoding: String) throws -> Data {
        switch encoding {
        case "identity": return data
        case "gzip", "x-gzip":
            var out = Data([0x1f, 0x8b, 8, 0, 0, 0, 0, 0, 0, 0xff])
            out.append(try deflate(data))
            out.append(littleEndian(crc32(data)))
            out.append(littleEndian(UInt32(truncatingIfNeeded: data.count)))
            return out
        case "deflate":
            var out = Data([0x78, 0x9c])
            out.append(try deflate(data))
            out.append(bigEndian(adler32(data)))
            return out
        default: throw Failure.malformed
        }
    }

    private static func gunzip(_ data: Data, limit: Int) throws -> Data {
        let bytes = [UInt8](data)
        guard bytes.count >= 18, bytes[0] == 0x1f, bytes[1] == 0x8b, bytes[2] == 8 else { throw Failure.malformed }
        let flags = bytes[3]
        var index = 10
        if flags & 0x04 != 0 {
            guard index + 2 <= bytes.count else { throw Failure.malformed }
            index += 2 + Int(bytes[index]) | Int(bytes[index + 1]) << 8
        }
        if flags & 0x08 != 0 { while index < bytes.count, bytes[index] != 0 { index += 1 }; index += 1 }
        if flags & 0x10 != 0 { while index < bytes.count, bytes[index] != 0 { index += 1 }; index += 1 }
        if flags & 0x02 != 0 { index += 2 }
        guard index <= bytes.count - 8 else { throw Failure.malformed }
        let output = try inflate(Data(bytes[index..<(bytes.count - 8)]), limit: limit)
        let trailer = Array(bytes[(bytes.count - 8)...])
        let crc = UInt32(trailer[0]) | UInt32(trailer[1]) << 8 | UInt32(trailer[2]) << 16 | UInt32(trailer[3]) << 24
        guard crc == crc32(output) else { throw Failure.malformed }
        return output
    }

    private static func zlibPayload(_ data: Data) -> Data? {
        let bytes = [UInt8](data.prefix(2))
        guard bytes.count == 2, bytes[0] & 0x0f == 8, (UInt16(bytes[0]) << 8 | UInt16(bytes[1])) % 31 == 0, data.count >= 6 else { return nil }
        return data.dropFirst(2).dropLast(4)
    }

    private static func inflate(_ data: Data, limit: Int) throws -> Data {
        try run(data, operation: COMPRESSION_STREAM_DECODE, limit: limit)
    }

    private static func deflate(_ data: Data) throws -> Data {
        try run(data, operation: COMPRESSION_STREAM_ENCODE, limit: Int.max)
    }

    private static func run(_ data: Data, operation: compression_stream_operation, limit: Int) throws -> Data {
        let streamPointer = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
        defer { streamPointer.deallocate() }
        guard compression_stream_init(streamPointer, operation, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else { throw Failure.malformed }
        defer { compression_stream_destroy(streamPointer) }
        let chunk = 64 * 1024
        let destination = UnsafeMutablePointer<UInt8>.allocate(capacity: chunk)
        defer { destination.deallocate() }
        var output = Data()
        let input = [UInt8](data)
        return try input.withUnsafeBufferPointer { source in
            streamPointer.pointee.src_ptr = source.baseAddress ?? UnsafePointer(destination)
            streamPointer.pointee.src_size = source.count
            while true {
                streamPointer.pointee.dst_ptr = destination
                streamPointer.pointee.dst_size = chunk
                let status = compression_stream_process(streamPointer, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                output.append(destination, count: chunk - streamPointer.pointee.dst_size)
                guard output.count <= limit else { throw Failure.tooLarge }
                switch status {
                case COMPRESSION_STATUS_OK: continue
                case COMPRESSION_STATUS_END: return output
                default: throw Failure.malformed
                }
            }
        }
    }

    static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xffff_ffff
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0..<8 { crc = crc & 1 == 1 ? (crc >> 1) ^ 0xedb8_8320 : crc >> 1 }
        }
        return ~crc
    }

    static func adler32(_ data: Data) -> UInt32 {
        var a: UInt32 = 1, b: UInt32 = 0
        for byte in data {
            a = (a + UInt32(byte)) % 65521
            b = (b + a) % 65521
        }
        return b << 16 | a
    }

    private static func littleEndian(_ value: UInt32) -> Data { withUnsafeBytes(of: value.littleEndian) { Data($0) } }
    private static func bigEndian(_ value: UInt32) -> Data { withUnsafeBytes(of: value.bigEndian) { Data($0) } }
}
