import Foundation
import zlib

enum OfficialSpecificationArchive {
    static let maximumInputBytes = OfficialAPISpecificationSource.maximumArchiveBytes
    static func extract(_ data: Data) throws -> Data {
        try require(data.count <= maximumInputBytes, "Specification input exceeds size limit")
        try require(data.starts(with: [0x50, 0x4b, 0x03, 0x04]), "Expected an Apple OpenAPI ZIP.")
        func number(_ offset: Int, _ width: Int) throws -> Int {
            try require(offset >= 0 && offset <= data.count - width, "Truncated ZIP")
            return (0..<width).reduce(0) { $0 | Int(data[offset + $1]) << ($1 * 8) }
        }
        let lower = max(0, data.count - 65_557)
        guard data.count >= 22,
              let end = stride(from: data.count - 22, through: lower, by: -1).first(where: { data[$0..<$0+4].elementsEqual([0x50, 0x4b, 0x05, 0x06]) }) else {
            throw OfficialAPISpecificationSource.invalid("ZIP end record missing")
        }
        try require(try number(end + 4, 2) == 0 && number(end + 6, 2) == 0 && number(end + 8, 2) == number(end + 10, 2), "Unsupported multi-volume ZIP")
        let count = try number(end + 10, 2), size = try number(end + 12, 4), start = try number(end + 16, 4)
        try require(count < 65_535 && start <= end && size == end - start && end + 22 + number(end + 20, 2) == data.count, "Invalid ZIP directory")
        var offset = start
        var members: [(offset: Int, encoded: Int, decoded: Int, method: Int, checksum: Int)] = []
        for _ in 0..<count {
            try require(try number(offset, 4) == 0x02014b50, "Invalid ZIP entry")
            let nameLength = try number(offset + 28, 2), extraLength = try number(offset + 30, 2), commentLength = try number(offset + 32, 2)
            let nameStart = offset + 46, next = nameStart + nameLength + extraLength + commentLength
            try require(next <= end, "Truncated ZIP directory")
            guard let name = String(data: data[nameStart..<nameStart+nameLength], encoding: .utf8) else { throw OfficialAPISpecificationSource.invalid("ZIP filename is not UTF-8") }
            if name.hasSuffix(".json") && !name.hasPrefix("__MACOSX/") {
                let flags = try number(offset + 8, 2), method = try number(offset + 10, 2)
                let encoded = try number(offset + 20, 4), decoded = try number(offset + 24, 4), local = try number(offset + 42, 4)
                try require(flags & 1 == 0 && [0, 8].contains(method) && decoded <= OfficialAPIResources.maximumDecodedBytes && encoded <= maximumInputBytes && local < start, "Unsupported or oversized ZIP member")
                members.append((local, encoded, decoded, method, try number(offset + 16, 4)))
            }
            offset = next
        }
        try require(offset == end && members.count == 1, "ZIP must contain exactly one bounded JSON specification")
        let member = members[0], local = member.offset
        try require(try number(local, 4) == 0x04034b50 && number(local + 8, 2) == member.method && number(local + 6, 2) & 1 == 0, "Invalid local ZIP header")
        let payloadStart = try local + 30 + number(local + 26, 2) + number(local + 28, 2)
        try require(payloadStart <= start && member.encoded <= start - payloadStart, "ZIP payload escapes data area")
        let encoded = Data(data[payloadStart..<payloadStart+member.encoded])
        let decoded = try member.method == 0 ? encoded : OfficialAPIResources.inflate(encoded, maximumEncodedBytes: maximumInputBytes, maximumDecodedBytes: member.decoded, windowBits: -15)
        try require(decoded.count == member.decoded, "ZIP decoded size mismatch")
        let checksum = decoded.withUnsafeBytes { crc32(0, $0.bindMemory(to: UInt8.self).baseAddress, uInt(decoded.count)) }
        try require(Int(checksum) == member.checksum, "ZIP checksum mismatch")
        return decoded
    }

    private static func require(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
        guard try condition() else { throw OfficialAPISpecificationSource.invalid(message) }
    }
}
