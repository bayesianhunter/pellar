import Foundation
import zlib

enum OfficialAPIResources {
    static let maximumEncodedBytes = 2 * 1024 * 1024
    static let maximumDecodedBytes = 16 * 1024 * 1024

    static func decode(_ encoded: Data, maximumDecodedBytes: Int = maximumDecodedBytes) throws -> Data {
        try inflate(encoded, maximumEncodedBytes: maximumEncodedBytes, maximumDecodedBytes: maximumDecodedBytes, windowBits: 15)
    }

    static func inflate(_ encoded: Data, maximumEncodedBytes: Int, maximumDecodedBytes: Int, windowBits: Int32) throws -> Data {
        guard !encoded.isEmpty, encoded.count <= maximumEncodedBytes,
              maximumDecodedBytes > 0, maximumDecodedBytes <= Self.maximumDecodedBytes else { throw invalid() }
        return try BoundedInflater.decode(encoded, maximumDecodedBytes: maximumDecodedBytes, windowBits: windowBits, failure: invalid())
    }

    private static func invalid() -> OpsError {
        .init(code: .configurationError, message: "Official API resource is corrupt, incomplete or exceeds its bounded decode limit.")
    }
}

enum BoundedInflater {
    static func decode(_ encoded: Data, maximumDecodedBytes: Int, windowBits: Int32, failure: OpsError) throws -> Data {
        guard !encoded.isEmpty, encoded.count <= UInt32.max else { throw failure }
        var buffer = [UInt8](repeating: 0, count: 32 * 1024)
        return try encoded.withUnsafeBytes { source in
            try buffer.withUnsafeMutableBytes { destination in
                var stream = z_stream()
                guard inflateInit2_(&stream, windowBits, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { throw failure }
                defer { inflateEnd(&stream) }
                stream.next_in = UnsafeMutablePointer(mutating: source.bindMemory(to: UInt8.self).baseAddress!)
                stream.avail_in = uInt(encoded.count)
                var output = Data()
                while true {
                    let previousInput = stream.avail_in
                    stream.next_out = destination.bindMemory(to: UInt8.self).baseAddress!
                    stream.avail_out = uInt(destination.count)
                    let status = zlib.inflate(&stream, Z_NO_FLUSH)
                    let written = destination.count - Int(stream.avail_out)
                    guard written <= maximumDecodedBytes - output.count else { throw failure }
                    output.append(destination.bindMemory(to: UInt8.self).baseAddress!, count: written)
                    if status == Z_STREAM_END {
                        guard stream.avail_in == 0 else { throw failure }
                        return output
                    }
                    guard status == Z_OK, written > 0 || stream.avail_in < previousInput else { throw failure }
                }
            }
        }
    }
}
