import CryptoKit
import Darwin
import Foundation
import zlib

public struct DevelopmentError: Error, CustomStringConvertible {
    public let description: String
    public init(_ description: String) { self.description = description }
}

enum DevelopmentIO {
    static let specificationURL = "https://developer.apple.com/sample-code/app-store-connect/app-store-connect-openapi-specification.zip"
    static let maximumResourceBytes = 16 * 1024 * 1024
    static func require(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
        guard try condition() else { throw DevelopmentError(message) }
    }
    static func read(_ url: URL, maximum: Int = 32 * 1024 * 1024) throws -> Data {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw DevelopmentError("Cannot open regular file: \(url.path)") }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var metadata = stat()
        try require(fstat(fd, &metadata) == 0 && metadata.st_mode & S_IFMT == S_IFREG, "Expected a regular file: \(url.path)")
        let data = try file.read(upToCount: maximum + 1) ?? Data()
        try require(data.count <= maximum, "File exceeds size limit: \(url.path)")
        return data
    }
    static func hash(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    static func object(_ data: Data) throws -> [String: Any] {
        guard let value = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw DevelopmentError("Expected JSON object") }
        return value
    }
    static func json(_ value: Any, pretty: Bool = true) throws -> Data {
        func render(_ value: Any, _ depth: Int) throws -> String {
            let indent = String(repeating: "  ", count: depth), next = indent + "  "
            if let object = value as? [String: Any] {
                if object.isEmpty { return "{}" }
                let rows = try object.keys.sorted().map { key in next + (try render(key, depth + 1)) + ": " + (try render(object[key]!, depth + 1)) }
                return "{\n" + rows.joined(separator: ",\n") + "\n" + indent + "}"
            }
            if let array = value as? [Any] {
                if array.isEmpty { return "[]" }
                return "[\n" + (try array.map { next + (try render($0, depth + 1)) }).joined(separator: ",\n") + "\n" + indent + "]"
            }
            let data = try JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .withoutEscapingSlashes])
            return String(decoding: data, as: UTF8.self)
        }
        if pretty { return Data((try render(value, 0) + "\n").utf8) }
        return try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes])
    }

    static func matches(_ pattern: String, _ text: String, group: Int = 1) throws -> [String] {
        let regex = try NSRegularExpression(pattern: pattern)
        return regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match in
            Range(match.range(at: group), in: text).map { String(text[$0]) }
        }
    }
    static func files(_ root: URL, skippingDirectory skipped: String? = nil) throws -> [URL] {
        guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey]) else {
            throw DevelopmentError("Cannot enumerate \(root.path)")
        }
        var result: [URL] = []
        for case let file as URL in walker {
            if let skipped, file.lastPathComponent == skipped {
                walker.skipDescendants()
                continue
            }
            let attributes = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            try require(attributes.isSymbolicLink != true, "Symlink is not a distribution input: \(file.path)")
            if attributes.isRegularFile == true { result.append(file) }
            else { try require((try FileManager.default.attributesOfItem(atPath: file.path))[.type] as? FileAttributeType == .typeDirectory, "Special file: \(file.path)") }
        }
        return result.sorted { $0.path < $1.path }
    }
    static func canonicalPath(_ url: URL) throws -> String {
        var cursor = url, tail: [String] = []
        while true {
            if let resolved = realpath(cursor.path, nil) {
                defer { free(resolved) }
                let base = String(cString: resolved)
                return tail.isEmpty ? base : (base == "/" ? "" : base) + "/" + tail.reversed().joined(separator: "/")
            }
            try require(errno == ENOENT && cursor.path != "/", "Cannot resolve filesystem path: \(url.path)")
            tail.append(cursor.lastPathComponent)
            cursor = cursor.deletingLastPathComponent()
        }
    }
    static func relativePath(_ file: URL, inside root: URL) throws -> String {
        let parent = URL(fileURLWithPath: try canonicalPath(root)).pathComponents
        let child = URL(fileURLWithPath: try canonicalPath(file)).pathComponents
        try require(child.count > parent.count && child.starts(with: parent), "File escapes source directory")
        return child.dropFirst(parent.count).joined(separator: "/")
    }
    static func write(_ data: Data, _ url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }
    static func temporary<T>(_ body: (URL) throws -> T) throws -> T {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("pellar-development-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: url) }
        return try body(url)
    }
    struct CommandResult { let status: Int32; let output: Data; let error: Data }
    static func command(_ executable: String, _ arguments: [String], directory: URL? = nil,
                        environment: [String: String]? = nil, check: Bool = true) throws -> CommandResult {
        try temporary { temporary in
            let stdout = temporary.appendingPathComponent("stdout"), stderr = temporary.appendingPathComponent("stderr")
            FileManager.default.createFile(atPath: stdout.path, contents: nil)
            FileManager.default.createFile(atPath: stderr.path, contents: nil)
            let out = try FileHandle(forWritingTo: stdout), err = try FileHandle(forWritingTo: stderr)
            defer { try? out.close(); try? err.close() }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable); process.arguments = arguments
            process.currentDirectoryURL = directory; process.standardOutput = out; process.standardError = err
            let allowed = ["PATH", "HOME", "CFFIXED_USER_HOME", "TMPDIR", "DEVELOPER_DIR", "SDKROOT", "CLANG_MODULE_CACHE_PATH", "SWIFTPM_MODULECACHE_OVERRIDE"]
            process.environment = environment ?? ProcessInfo.processInfo.environment.filter { allowed.contains($0.key) }
            try process.run(); process.waitUntilExit()
            let result = CommandResult(status: process.terminationStatus, output: try read(stdout), error: try read(stderr))
            if check && result.status != 0 {
                throw DevelopmentError("\(executable) exited \(result.status): \(String(decoding: result.error, as: UTF8.self))")
            }
            return result
        }
    }
    static func compress(_ data: Data) throws -> Data {
        var count = compressBound(uLong(data.count)), buffer = [UInt8](repeating: 0, count: Int(compressBound(uLong(data.count))))
        let status = data.withUnsafeBytes { input in buffer.withUnsafeMutableBytes { output in
            compress2(output.bindMemory(to: UInt8.self).baseAddress!, &count, input.bindMemory(to: UInt8.self).baseAddress!, uLong(data.count), 9)
        } }
        try require(status == Z_OK, "Cannot compress resource")
        return Data(buffer.prefix(Int(count)))
    }
    static func inflate(_ data: Data, windowBits: Int32 = -15, maximum: Int = maximumResourceBytes) throws -> Data {
        try require(!data.isEmpty && maximum > 0 && maximum <= maximumResourceBytes, "Invalid ZIP decode bounds")
        var stream = z_stream()
        try require(inflateInit2_(&stream, windowBits, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK, "Cannot initialize ZIP decoder")
        defer { inflateEnd(&stream) }
        return try data.withUnsafeBytes { input in
            stream.next_in = UnsafeMutablePointer(mutating: input.bindMemory(to: UInt8.self).baseAddress!)
            stream.avail_in = uInt(data.count)
            var output = Data(), buffer = [UInt8](repeating: 0, count: 32 * 1024)
            while true {
                let before = stream.avail_in
                let status = try buffer.withUnsafeMutableBytes { bytes -> Int32 in
                    stream.next_out = bytes.bindMemory(to: UInt8.self).baseAddress!; stream.avail_out = uInt(bytes.count)
                    let status = zlib.inflate(&stream, Z_NO_FLUSH)
                    let count = bytes.count - Int(stream.avail_out)
                    try require(count <= maximum - output.count, "ZIP member exceeds decoded limit")
                    output.append(bytes.bindMemory(to: UInt8.self).baseAddress!, count: count)
                    return status
                }
                if status == Z_STREAM_END { try require(stream.avail_in == 0, "Trailing ZIP member bytes"); return output }
                try require(status == Z_OK && (stream.avail_in < before || stream.avail_out == 0), "Invalid compressed ZIP member")
            }
        }
    }
}
