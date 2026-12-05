import PellarASC
import PellarCore
import Foundation

/// Follows Apple's `uploadOperations` for builds and App Store assets alike, so
/// it must stay independent of file type: it checks only byte ranges.
public enum AppleUploadOperations {
    public struct Reservation: Equatable, Sendable {
        public let fileName: String?
        public let fileSize: Int64?
        public let operations: [ASCUploadOperation]

        public init(fileName: String?, fileSize: Int64?, operations: [ASCUploadOperation]) {
            self.fileName = fileName
            self.fileSize = fileSize
            self.operations = operations
        }
    }

    public static func fileSize(path: String) throws -> Int64 {
        let attributes = try FileManager.default.attributesOfItem(atPath: path)
        guard let number = attributes[.size] as? NSNumber else {
            throw ReleasePlanValidationError(issues: ["Could not read the local file size"])
        }
        return number.int64Value
    }

    /// Requires a complete, non-overlapping cover of the file: Apple accepts a
    /// truncated upload and rejects it only after commit.
    public static func validated(
        _ reservation: Reservation,
        expectedSize: Int64
    ) throws -> [ASCUploadOperation] {
        guard reservation.fileSize == expectedSize,
            reservation.fileName?.isEmpty == false,
            !reservation.operations.isEmpty
        else {
            throw ReleasePlanValidationError(issues: [
                "Apple reservation does not match the local file size or has no operations"
            ])
        }
        let operations = reservation.operations.sorted {
            let leftOffset = $0.offset ?? Int64.max
            let rightOffset = $1.offset ?? Int64.max
            if leftOffset != rightOffset { return leftOffset < rightOffset }
            return ($0.partNumber ?? Int64.max) < ($1.partNumber ?? Int64.max)
        }
        var cursor: Int64 = 0
        var parts = Set<Int64>()
        for operation in operations {
            let offset = try requiredInt(operation.offset, label: "offset")
            let length = try requiredInt(operation.length, label: "length")
            // Apple omits `partNumber` on single-part asset reservations, so it is
            // optional. Don't synthesize one: it could collide with a real part
            // number. Contiguity and the final size check guarantee coverage.
            if let declaredPart = operation.partNumber {
                guard parts.insert(declaredPart).inserted else {
                    throw ReleasePlanValidationError(issues: [
                        "Apple upload operations must be unique, contiguous, positive, and HTTPS"
                    ])
                }
            }
            guard offset == cursor, length > 0,
                let url = operation.url, URL(string: url)?.scheme == "https",
                operation.method?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            else {
                throw ReleasePlanValidationError(issues: [
                    "Apple upload operations must be unique, contiguous, positive, and HTTPS"
                ])
            }
            for header in operation.requestHeaders ?? [] {
                guard header.name?.isEmpty == false, header.value != nil else {
                    throw ReleasePlanValidationError(issues: [
                        "Apple upload operation contains an incomplete required header"
                    ])
                }
            }
            let (end, overflow) = offset.addingReportingOverflow(length)
            guard !overflow, end <= expectedSize else {
                throw ReleasePlanValidationError(issues: [
                    "Apple upload operation range exceeds the local file"
                ])
            }
            cursor = end
        }
        guard cursor == expectedSize else {
            throw ReleasePlanValidationError(issues: [
                "Apple upload operations do not cover the complete local file"
            ])
        }
        return operations
    }

    public static func readBytes(path: String, offset: Int64, length: Int64) throws -> Data {
        guard offset >= 0, length > 0, length <= Int64(Int.max) else {
            throw ReleasePlanValidationError(issues: ["Invalid upload operation byte range"])
        }
        let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(offset))
        let data = try handle.read(upToCount: Int(length)) ?? Data()
        guard data.count == Int(length) else {
            throw ReleasePlanValidationError(issues: [
                "Local file is shorter than the range Apple asked for"
            ])
        }
        return data
    }

    /// Evidence never records the signed URL or its query: they carry
    /// short-lived credentials.
    public static func execute(
        operations: [ASCUploadOperation],
        path: String,
        transport: any BuildUploadBinaryTransporting
    ) async throws -> [JSONValue] {
        var evidence: [JSONValue] = []
        for operation in operations {
            let offset = try requiredInt(operation.offset, label: "offset")
            let length = try requiredInt(operation.length, label: "length")
            let bytes = try readBytes(path: path, offset: offset, length: length)
            let response = try await transport.upload(operation: operation, bytes: bytes)
            evidence.append(.object([
                "part_number": operation.partNumber.map(JSONValue.uploadInt64) ?? .null,
                "offset": .uploadInt64(offset),
                "length": .uploadInt64(length),
                "http_status": .int(response.statusCode),
                "entity_tag_present": .bool(response.entityTag != nil),
            ]))
        }
        return evidence
    }

    public static func requiredInt(_ value: Int64?, label: String) throws -> Int64 {
        guard let value else {
            throw ReleasePlanValidationError(issues: ["Apple upload operation is missing \(label)"])
        }
        return value
    }
}

extension JSONValue {
    /// A value too large for `JSONValue.int` is recorded as a string, not truncated.
    static func uploadInt64(_ value: Int64) -> JSONValue {
        if value > Int64(Int.max) { return .string(String(value)) }
        if value < Int64(Int.min) { return .string(String(value)) }
        return .int(Int(value))
    }
}
