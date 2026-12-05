import CryptoKit
import Darwin
import Foundation
import PellarCore

struct XcodeLocalExportOptions {
    let bytes: Data
    let sha256: String

    init(plan: ReleasePlan) throws {
        do {
            bytes = try SecureLocalFile.readBoundedRegularFile(at: plan.export.optionsPath,
                maximumBytes: 1_024 * 1_024, followsSymlink: true, subject: "Xcode export options")
        } catch let error as SecureLocalFile.Error {
            throw ReleasePlanValidationError(issues: [error.message])
        }
        sha256 = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        if let planned = plan.export.generatedOptionsSHA256, planned != sha256 {
            throw ReleasePlanValidationError(issues: ["Export options differ from the bytes sealed in the release plan."])
        }
        guard let options = try PropertyListSerialization.propertyList(from: bytes, format: nil) as? [String: Any],
              options["destination"] == nil || options["destination"] as? String == "export" else {
            throw ReleasePlanValidationError(issues: ["Local Xcode export requires a dictionary with destination export or Xcode's default local destination."])
        }
        if let manage = options["manageAppVersionAndBuildNumber"],
           !(CFGetTypeID(manage as CFTypeRef) == CFBooleanGetTypeID() && (manage as? Bool) == false) {
            throw ReleasePlanValidationError(issues: ["manageAppVersionAndBuildNumber must be false because the immutable plan binds the exported IPA build."])
        }
    }

    func withStagedFile<T>(named name: String, perform: (URL) async throws -> T) async throws -> T {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("pellar-export-\(UUID().uuidString)")
        guard mkdir(directory.path, 0o700) == 0 else {
            throw ReleasePlanValidationError(issues: ["Could not create a private directory for the checked export options."])
        }
        let file = directory.appendingPathComponent(name)
        defer {
            unlink(file.path)
            rmdir(directory.path)
        }
        guard try SecureLocalFile.publishPrivate(bytes, at: file.path, replacingExisting: false) else {
            throw ReleasePlanValidationError(issues: ["The temporary export options path is already occupied."])
        }
        return try await perform(file)
    }
}
