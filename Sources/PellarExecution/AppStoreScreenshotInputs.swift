import Darwin
import Foundation
import PellarCore

/// The same bounded source snapshot is used by preflight and screenshot upload.
public enum AppStoreScreenshotInputs {
    static let maximumPreparedFileBytes = 50 * 1_024 * 1_024
    static let maximumPreparedBatchBytes = 512 * 1_024 * 1_024

    public static func validate(_ sets: [ReleasePlan.AppStoreIntent.ScreenshotSet]) throws {
        var total = 0
        for file in sets.flatMap(\.files) {
            total += try snapshot(path: file.path, sha256: file.sha256).count
            guard total <= maximumPreparedBatchBytes else {
                throw ReleasePlanValidationError(issues: ["Screenshot batch exceeds the 512 MiB snapshot limit"])
            }
        }
    }

    static func snapshot(path: String, sha256: String) throws -> Data {
        let descriptor = Darwin.open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else {
            throw ReleasePlanValidationError(issues: ["Screenshot source must open without following a symlink"])
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG,
              metadata.st_size > 0, metadata.st_size <= Self.maximumPreparedFileBytes else {
            throw ReleasePlanValidationError(issues: ["Screenshot must be a nonempty regular file within the 50 MiB snapshot limit"])
        }
        var bytes = Data()
        while true {
            let capacity = min(1 << 20, Self.maximumPreparedFileBytes + 1 - bytes.count)
            guard capacity > 0 else {
                throw ReleasePlanValidationError(issues: ["Screenshot exceeds the 50 MiB prepared-source limit"])
            }
            let chunk = try handle.read(upToCount: capacity) ?? Data()
            if chunk.isEmpty { break }
            bytes.append(chunk)
            if bytes.count > Self.maximumPreparedFileBytes {
                throw ReleasePlanValidationError(issues: ["Screenshot exceeds the 50 MiB prepared-source limit"])
            }
        }
        guard !bytes.isEmpty else {
            throw ReleasePlanValidationError(issues: ["Screenshot is empty"])
        }
        guard AppStoreScreenshotChecksum.sha256(data: bytes) == sha256 else {
            throw ReleasePlanValidationError(issues: ["Screenshot no longer matches the digest the plan sealed"])
        }
        return bytes
    }

}
