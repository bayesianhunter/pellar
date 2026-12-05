import PellarASC
import PellarCore
import Foundation
import Testing

@testable import PellarExecution

/// Each case fails when its own guard is inverted; a perfectly formed
/// reservation alone would leave a weakened guard green.
@Suite("Apple upload operation descriptors")
struct AppleUploadOperationsTests {
    private func operation(
        method: String? = "PUT",
        url: String? = "https://upload.example.invalid/part-1",
        offset: Int64?,
        length: Int64?,
        partNumber: Int64?,
        headers: [[String: Any]] = [["name": "X-Apple-Part", "value": "one"]]
    ) throws -> ASCUploadOperation {
        var payload: [String: Any] = ["requestHeaders": headers]
        if let method { payload["method"] = method }
        if let url { payload["url"] = url }
        if let offset { payload["offset"] = offset }
        if let length { payload["length"] = length }
        if let partNumber { payload["partNumber"] = partNumber }
        let data = try JSONSerialization.data(withJSONObject: payload)
        return try JSONDecoder().decode(ASCUploadOperation.self, from: data)
    }

    private func reservation(
        fileName: String? = "PellarSample.ipa",
        fileSize: Int64? = 6,
        _ operations: [ASCUploadOperation]
    ) -> AppleUploadOperations.Reservation {
        .init(fileName: fileName, fileSize: fileSize, operations: operations)
    }

    private func twoContiguousParts() throws -> [ASCUploadOperation] {
        [
            try operation(offset: 0, length: 3, partNumber: 1),
            try operation(offset: 3, length: 3, partNumber: 2),
        ]
    }

    @Test("a complete, contiguous cover is accepted and ordered by offset")
    func happyPath() throws {
        let parts = try twoContiguousParts()
        let validated = try AppleUploadOperations.validated(
            reservation([parts[1], parts[0]]), expectedSize: 6
        )
        #expect(validated.map(\.offset) == [0, 3])
        #expect(validated.map(\.partNumber) == [1, 2])
    }

    @Test("descriptors that stop short of the file are rejected")
    func incompleteCoverage() throws {
        let parts = [try operation(offset: 0, length: 3, partNumber: 1)]
        #expect(throws: ReleasePlanValidationError.self) {
            try AppleUploadOperations.validated(reservation(parts), expectedSize: 6)
        }
    }

    @Test("a gap between parts is rejected even when the total length adds up")
    func nonContiguous() throws {
        let parts = [
            try operation(offset: 0, length: 3, partNumber: 1),
            try operation(offset: 4, length: 3, partNumber: 2),
        ]
        // Matching sizes, so the reservation guard does not mask the contiguity check.
        #expect(throws: ReleasePlanValidationError.self) {
            try AppleUploadOperations.validated(reservation(fileSize: 7, parts), expectedSize: 7)
        }
    }

    @Test("a repeated part number is rejected")
    func duplicatePartNumber() throws {
        let parts = [
            try operation(offset: 0, length: 3, partNumber: 1),
            try operation(offset: 3, length: 3, partNumber: 1),
        ]
        #expect(throws: ReleasePlanValidationError.self) {
            try AppleUploadOperations.validated(reservation(parts), expectedSize: 6)
        }
    }

    @Test("a range that runs past the end of the local file is rejected")
    func rangeExceedsFile() throws {
        let parts = [try operation(offset: 0, length: 9, partNumber: 1)]
        #expect(throws: ReleasePlanValidationError.self) {
            try AppleUploadOperations.validated(reservation(parts), expectedSize: 6)
        }
    }

    @Test("a non-HTTPS destination is rejected")
    func plaintextDestination() throws {
        let parts = [
            try operation(url: "http://upload.example.invalid/part", offset: 0, length: 6, partNumber: 1)
        ]
        #expect(throws: ReleasePlanValidationError.self) {
            try AppleUploadOperations.validated(reservation(parts), expectedSize: 6)
        }
    }

    @Test("a missing method is rejected")
    func missingMethod() throws {
        let parts = [try operation(method: nil, offset: 0, length: 6, partNumber: 1)]
        #expect(throws: ReleasePlanValidationError.self) {
            try AppleUploadOperations.validated(reservation(parts), expectedSize: 6)
        }
    }

    @Test("a zero-length part is rejected")
    func zeroLength() throws {
        let parts = [
            try operation(offset: 0, length: 0, partNumber: 1),
            try operation(offset: 0, length: 6, partNumber: 2),
        ]
        #expect(throws: ReleasePlanValidationError.self) {
            try AppleUploadOperations.validated(reservation(parts), expectedSize: 6)
        }
    }

    @Test("missing offset or length is rejected rather than defaulted")
    func missingIntegers() throws {
        for parts in [
            [try operation(offset: nil, length: 6, partNumber: 1)],
            [try operation(offset: 0, length: nil, partNumber: 1)],
        ] {
            #expect(throws: ReleasePlanValidationError.self) {
                try AppleUploadOperations.validated(reservation(parts), expectedSize: 6)
            }
        }
    }

    /// Apple omits `partNumber` on single-part asset reservations such as screenshots.
    @Test("a single-part reservation without a part number is accepted")
    func singlePartWithoutPartNumberIsAccepted() throws {
        let parts = [try operation(offset: 0, length: 6, partNumber: nil)]
        let validated = try AppleUploadOperations.validated(
            reservation(parts), expectedSize: 6
        )
        #expect(validated.count == 1)
        #expect(validated[0].partNumber == nil)
    }

    @Test("declared part numbers are still deduplicated, and absent ones do not collide")
    func partNumberUniquenessSurvives() throws {
        let duplicated = [
            try operation(offset: 0, length: 3, partNumber: 1),
            try operation(offset: 3, length: 3, partNumber: 1),
        ]
        #expect(throws: ReleasePlanValidationError.self) {
            try AppleUploadOperations.validated(reservation(duplicated), expectedSize: 6)
        }

        let mixed = [
            try operation(offset: 0, length: 3, partNumber: nil),
            try operation(offset: 3, length: 3, partNumber: 1),
        ]
        #expect(try AppleUploadOperations.validated(reservation(mixed), expectedSize: 6).count == 2)
    }

    @Test("a header Apple marked required but left incomplete is rejected")
    func incompleteHeader() throws {
        let parts = [
            try operation(offset: 0, length: 6, partNumber: 1, headers: [["name": "X-Apple-Part"]])
        ]
        #expect(throws: ReleasePlanValidationError.self) {
            try AppleUploadOperations.validated(reservation(parts), expectedSize: 6)
        }
    }

    @Test("a reservation whose size or name does not match the local file is rejected")
    func reservationMismatch() throws {
        let parts = try twoContiguousParts()
        #expect(throws: ReleasePlanValidationError.self) {
            try AppleUploadOperations.validated(reservation(fileSize: 5, parts), expectedSize: 6)
        }
        #expect(throws: ReleasePlanValidationError.self) {
            try AppleUploadOperations.validated(reservation(fileName: "", parts), expectedSize: 6)
        }
        #expect(throws: ReleasePlanValidationError.self) {
            try AppleUploadOperations.validated(reservation([]), expectedSize: 6)
        }
    }

    @Test("byte reads are bounded by the file and by the requested range")
    func readBytes() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("apple-upload-\(UUID().uuidString).bin")
        try Data("abcdef".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        #expect(try AppleUploadOperations.readBytes(path: url.path, offset: 3, length: 3)
            == Data("def".utf8))
        #expect(throws: ReleasePlanValidationError.self) {
            try AppleUploadOperations.readBytes(path: url.path, offset: 0, length: 0)
        }
        #expect(throws: ReleasePlanValidationError.self) {
            try AppleUploadOperations.readBytes(path: url.path, offset: -1, length: 3)
        }
        // Catches the file shrinking between reservation and upload.
        #expect(throws: ReleasePlanValidationError.self) {
            try AppleUploadOperations.readBytes(path: url.path, offset: 4, length: 6)
        }
    }
}
