import CryptoKit
import Darwin
import Foundation
import PellarCore

enum ProjectSetupStore {
    @TaskLocal static var beforeCommit: (@Sendable () throws -> Void)?

    static func read(_ path: String, forWriting: Bool = true) throws -> Data {
        var metadata = stat()
        guard lstat(path, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG,
              !forWriting || metadata.st_uid == geteuid() else {
            throw OpsError(code: .configurationError, message: "Configuration requires a regular project registry file owned by the current user when saving.")
        }
        return try SecureLocalFile.readBoundedRegularFile(at: path, maximumBytes: 65_536, subject: "project configuration")
    }

    static func exists(_ path: String) throws -> Bool {
        var metadata = stat()
        if lstat(path, &metadata) == 0 { return true }
        guard errno == ENOENT else {
            throw OpsError(code: .configurationError, message: "Cannot inspect project configuration path.")
        }
        return false
    }

    static func create(_ data: Data, at path: String) throws {
        try validateSize(data)
        let parent = (path as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true,
                                               attributes: [.posixPermissions: 0o700])
        var metadata = stat()
        guard lstat(parent, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFDIR,
              metadata.st_uid == geteuid() else {
            throw OpsError(code: .configurationError, message: "Project registry directory must be owned by the current user and not a symlink.")
        }
        try withLock(path) {
            try beforeCommit?()
            guard try SecureLocalFile.publishPrivate(data, at: path, replacingExisting: false) else {
                throw OpsError(code: .configurationError, message: "Project configuration already exists; rerun to review it. Nothing was overwritten.")
            }
        }
    }

    static func commit(_ data: Data, replacing original: Data, at path: String) throws {
        try validateSize(data)
        try withLock(path) {
            try beforeCommit?()
            guard try read(path) == original else {
                throw OpsError(code: .configurationError, message: "Project registry changed during configuration. Rerun to use the current policy; nothing was overwritten.")
            }
            try SecureLocalFile.publishPrivate(data, at: path, replacingExisting: true)
        }
    }

    private static func validateSize(_ data: Data) throws {
        guard data.count <= 65_536 else {
            throw OpsError(code: .configurationError, message: "Project configuration exceeds the 64 KiB limit; nothing was written.")
        }
    }

    private static func withLock(_ path: String, action: () throws -> Void) throws {
        let directory = (try LocalConfiguration.path() as NSString).deletingLastPathComponent + "/setup-locks"
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true,
                                               attributes: [.posixPermissions: 0o700])
        var directoryMetadata = stat()
        guard lstat(directory, &directoryMetadata) == 0, directoryMetadata.st_mode & S_IFMT == S_IFDIR,
              directoryMetadata.st_uid == geteuid(), directoryMetadata.st_mode & 0o077 == 0 else {
            throw OpsError(code: .configurationError, message: "Project setup lock directory must be private and not a symlink.")
        }
        let name = SHA256.hash(data: Data(URL(fileURLWithPath: path).resolvingSymlinksInPath().path.utf8))
            .map { String(format: "%02x", $0) }.joined()
        let fd = open(directory + "/" + name, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw OpsError(code: .configurationError, message: "Cannot lock project configuration.") }
        defer { close(fd) }
        var metadata = stat()
        guard fstat(fd, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG,
              metadata.st_uid == geteuid(), metadata.st_mode & 0o077 == 0, flock(fd, LOCK_EX) == 0 else {
            throw OpsError(code: .configurationError, message: "Invalid project configuration lock.")
        }
        defer { flock(fd, LOCK_UN) }
        try action()
    }
}
