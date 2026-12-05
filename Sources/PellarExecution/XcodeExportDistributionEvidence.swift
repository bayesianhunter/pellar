import PellarCore
import CryptoKit
import Darwin
import Foundation

/// One bounded byte snapshot of Xcode's distribution bundle. The journal
/// stores only its canonical manifest, never signed URLs or log contents.
enum XcodeExportDistributionEvidence {
    static let manifestKey = "xcode_export_distribution_manifest"
    static let digestKey = "xcode_export_distribution_sha256"
    private static let maximumFileBytes = 8 * 1_024 * 1_024
    private static let maximumBundleBytes = 64 * 1_024 * 1_024
    private static let maximumFiles = 64

    struct Manifest: Codable, Equatable {
        struct File: Codable, Equatable { let name: String; let bytes: Int; let sha256: String }
        let schemaVersion: String
        let planHash: String
        let exportAttemptID: String
        let directory: String
        let contentDeliveryPresent: Bool
        let files: [File]
    }
    struct Snapshot {
        let manifest: Manifest
        let contents: [String: Data]
        var evidence: [String: JSONValue] {
            get throws {
                [manifestKey: .object(try CanonicalJSON.object(from: manifest)),
                 digestKey: .string(try CanonicalJSON.sha256(of: manifest))]
            }
        }
        func text(_ name: String) throws -> String? {
            guard let bytes = contents[name] else { return nil }
            guard let text = String(data: bytes, encoding: .utf8) else { throw invalid("Distribution log must be UTF-8") }
            return text
        }
        func requireText(_ name: String) throws -> String {
            guard let value = try text(name) else { throw invalid("Distribution evidence file is missing") }
            return value
        }
        func validateRecorded(_ commandEvidence: [String: JSONValue]) throws {
            let current = try evidence
            guard commandEvidence[manifestKey] == current[manifestKey], commandEvidence[digestKey] == current[digestKey] else {
                throw invalid("Distribution evidence is missing or differs from the original command completion")
            }
        }
    }

    /// Production command streams have durable path/hash/length evidence.
    /// A path is read only once and must match all three original bindings.
    static func stderrSnapshot(_ evidence: [String: JSONValue]) throws -> String {
        if let pathValue = evidence["command_stderr_log_path"] {
            guard case .string(let path) = pathValue,
                  case .string(let digest)? = evidence["command_stderr_log_sha256"],
                  let bytes = try SecureLocalFile.readBoundedRegularFileIfPresent(at: path,
                    maximumBytes: 64 * 1_024 * 1_024, requiresPrivateOwnership: true, subject: "Recorded Xcode export stderr"),
                  hash(bytes) == digest, evidence["command_stderr_log_bytes"] == .int(bytes.count),
                  let text = String(data: bytes, encoding: .utf8) else { throw invalid("Recorded Xcode export stderr is missing or changed") }
            return text
        }
        guard case .string(let text)? = evidence["command_stderr"], text.utf8.count <= 64 * 1_024 * 1_024 else {
            throw invalid("Xcode export stderr snapshot is unavailable")
        }
        return text
    }
    static func read(commandEvidence: [String: JSONValue], plan: ReleasePlan, attemptID: String) throws -> Snapshot {
        try read(stderr: stderrSnapshot(commandEvidence), plan: plan, attemptID: attemptID)
    }
    /// Recovery supplies its already hash-verified stderr bytes here. Neither
    /// this reader nor capture subsequently reopens the mutable stream path.
    static func read(stderr: String, plan: ReleasePlan, attemptID: String) throws -> Snapshot {
        let regex = try NSRegularExpression(pattern: #"Created bundle at path \"([^\"]+\.xcdistributionlogs)\""#)
        let matches = regex.matches(in: stderr, range: NSRange(stderr.startIndex..., in: stderr))
        let directories = Set(matches.compactMap { match -> String? in
            Range(match.range(at: 1), in: stderr).map { String(stderr[$0]) }
        })
        guard directories.count == 1, let directory = directories.first, directory.hasPrefix("/"),
              URL(fileURLWithPath: directory).standardized.path == directory,
              UUID(uuidString: attemptID)?.uuidString.lowercased() == attemptID.lowercased() else {
            throw invalid("Xcode export needs one exact normalized distribution bundle and durable attempt")
        }
        let descriptor = open(directory, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw invalid("Distribution bundle must be an accessible non-symlink directory") }
        defer { close(descriptor) }
        var before = stat()
        guard fstat(descriptor, &before) == 0, before.st_mode & S_IFMT == S_IFDIR, before.st_uid == geteuid() else {
            throw invalid("Distribution bundle must be a current-user-owned directory")
        }
        let names = try fileNames(descriptor)
        guard names.count <= maximumFiles else { throw invalid("Distribution bundle exceeds the file-count bound") }
        var contents: [String: Data] = [:], files: [Manifest.File] = [], total = 0
        for name in names {
            let bytes = try readFile(descriptor, name: name)
            total += bytes.count
            guard total <= maximumBundleBytes else { throw invalid("Distribution bundle exceeds the byte bound") }
            contents[name] = bytes
            files.append(.init(name: name, bytes: bytes.count, sha256: hash(bytes)))
        }
        var after = stat()
        guard fstat(descriptor, &after) == 0, unchanged(before, after), try fileNames(descriptor) == names else {
            throw invalid("Distribution bundle changed while its evidence was read")
        }
        return .init(manifest: .init(schemaVersion: PellarSchemaVersion.v1, planHash: plan.planHash,
            exportAttemptID: attemptID.lowercased(), directory: directory,
            contentDeliveryPresent: contents["ContentDelivery.log"] != nil, files: files), contents: contents)
    }
    private static func fileNames(_ descriptor: Int32) throws -> [String] {
        // Open an independent enumeration descriptor; dup would share the
        // directory cursor and make the second stability check appear empty.
        let listing = openat(descriptor, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard listing >= 0 else { throw invalid("Distribution directory cannot be enumerated") }
        guard let stream = fdopendir(listing) else { close(listing); throw invalid("Distribution directory cannot be enumerated") }
        defer { closedir(stream) }
        var names: [String] = []
        errno = 0
        while let entry = readdir(stream) {
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(NAME_MAX) + 1) { String(validatingCString: $0) }
            }
            guard let name else { throw invalid("Distribution filenames must be UTF-8") }
            if name == "." || name == ".." { continue }
            guard !name.isEmpty, !name.contains("/"), !name.contains("\n"), names.count < maximumFiles else {
                throw invalid("Distribution bundle has an unsupported filename or file count")
            }
            names.append(name)
        }
        guard errno == 0 else { throw invalid("Distribution directory enumeration failed") }
        return names.sorted()
    }
    private static func readFile(_ directory: Int32, name: String) throws -> Data {
        let descriptor = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw invalid("Distribution evidence must be accessible without following symlinks") }
        defer { close(descriptor) }
        var before = stat()
        guard fstat(descriptor, &before) == 0, before.st_mode & S_IFMT == S_IFREG,
              before.st_uid == geteuid(), before.st_size >= 0, before.st_size <= maximumFileBytes else {
            throw invalid("Distribution evidence must be a bounded current-user-owned regular file")
        }
        var bytes = Data(), buffer = [UInt8](repeating: 0, count: 64 * 1_024)
        while true {
            let count = buffer.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, $0.count) }
            if count < 0, errno == EINTR { continue }
            guard count >= 0 else { throw invalid("Distribution evidence could not be read") }
            if count == 0 { break }
            guard bytes.count + count <= maximumFileBytes else { throw invalid("Distribution evidence grew beyond its bound") }
            bytes.append(contentsOf: buffer.prefix(count))
        }
        var after = stat()
        guard fstat(descriptor, &after) == 0, unchanged(before, after), bytes.count == after.st_size else {
            throw invalid("Distribution evidence changed while its bytes were read")
        }
        return bytes
    }
    private static func unchanged(_ lhs: stat, _ rhs: stat) -> Bool {
        lhs.st_dev == rhs.st_dev && lhs.st_ino == rhs.st_ino && lhs.st_size == rhs.st_size
            && lhs.st_mtimespec.tv_sec == rhs.st_mtimespec.tv_sec && lhs.st_mtimespec.tv_nsec == rhs.st_mtimespec.tv_nsec
            && lhs.st_ctimespec.tv_sec == rhs.st_ctimespec.tv_sec && lhs.st_ctimespec.tv_nsec == rhs.st_ctimespec.tv_nsec
    }
    private static func hash(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    private static func invalid(_ message: String) -> ReleasePlanValidationError { .init(issues: [message]) }
}
