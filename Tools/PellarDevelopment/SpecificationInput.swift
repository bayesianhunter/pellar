import Foundation
import zlib

struct SpecificationInput {
    static let maximumInputBytes = 32 * 1024 * 1024
    static func extract(_ data: Data) throws -> Data {
        try DevelopmentIO.require(data.count <= maximumInputBytes, "Specification input exceeds size limit")
        guard data.starts(with: [0x50, 0x4b, 0x03, 0x04]) else {
            try DevelopmentIO.require(data.count <= DevelopmentIO.maximumResourceBytes, "Specification exceeds decoded limit")
            return data
        }
        func number(_ offset: Int, _ width: Int) throws -> Int {
            try DevelopmentIO.require(offset >= 0 && offset <= data.count - width, "Truncated ZIP")
            return (0..<width).reduce(0) { $0 | Int(data[offset + $1]) << ($1 * 8) }
        }
        let lower = max(0, data.count - 65_557)
        guard data.count >= 22,
              let end = stride(from: data.count - 22, through: lower, by: -1).first(where: { data[$0..<$0+4].elementsEqual([0x50, 0x4b, 0x05, 0x06]) }) else {
            throw DevelopmentError("ZIP end record missing")
        }
        try DevelopmentIO.require(try number(end + 4, 2) == 0 && number(end + 6, 2) == 0 && number(end + 8, 2) == number(end + 10, 2), "Unsupported multi-volume ZIP")
        let count = try number(end + 10, 2), size = try number(end + 12, 4), start = try number(end + 16, 4)
        try DevelopmentIO.require(count < 65_535 && start <= end && size == end - start && end + 22 + number(end + 20, 2) == data.count, "Invalid ZIP directory")
        var offset = start
        var members: [(offset: Int, encoded: Int, decoded: Int, method: Int, checksum: Int)] = []
        for _ in 0..<count {
            try DevelopmentIO.require(try number(offset, 4) == 0x02014b50, "Invalid ZIP entry")
            let nameLength = try number(offset + 28, 2), extraLength = try number(offset + 30, 2), commentLength = try number(offset + 32, 2)
            let nameStart = offset + 46, next = nameStart + nameLength + extraLength + commentLength
            try DevelopmentIO.require(next <= end, "Truncated ZIP directory")
            guard let name = String(data: data[nameStart..<nameStart+nameLength], encoding: .utf8) else { throw DevelopmentError("ZIP filename is not UTF-8") }
            if name.hasSuffix(".json") && !name.hasPrefix("__MACOSX/") {
                let flags = try number(offset + 8, 2), method = try number(offset + 10, 2)
                let encoded = try number(offset + 20, 4), decoded = try number(offset + 24, 4), local = try number(offset + 42, 4)
                try DevelopmentIO.require(flags & 1 == 0 && [0, 8].contains(method) && decoded <= DevelopmentIO.maximumResourceBytes && encoded <= maximumInputBytes && local < start, "Unsupported or oversized ZIP member")
                members.append((local, encoded, decoded, method, try number(offset + 16, 4)))
            }
            offset = next
        }
        try DevelopmentIO.require(offset == end && members.count == 1, "ZIP must contain exactly one bounded JSON specification")
        let member = members[0], local = member.offset
        try DevelopmentIO.require(try number(local, 4) == 0x04034b50 && number(local + 8, 2) == member.method && number(local + 6, 2) & 1 == 0, "Invalid local ZIP header")
        let payloadStart = try local + 30 + number(local + 26, 2) + number(local + 28, 2)
        try DevelopmentIO.require(payloadStart <= start && member.encoded <= start - payloadStart, "ZIP payload escapes data area")
        let encoded = Data(data[payloadStart..<payloadStart+member.encoded])
        let decoded = try member.method == 0 ? encoded : DevelopmentIO.inflate(encoded)
        try DevelopmentIO.require(decoded.count == member.decoded, "ZIP decoded size mismatch")
        let checksum = decoded.withUnsafeBytes { crc32(0, $0.bindMemory(to: UInt8.self).baseAddress, uInt(decoded.count)) }
        try DevelopmentIO.require(Int(checksum) == member.checksum, "ZIP checksum mismatch")
        return decoded
    }
}
