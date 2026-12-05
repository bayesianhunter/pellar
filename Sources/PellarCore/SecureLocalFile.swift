import Darwin
import Foundation

/// `ReleaseAuthorizationArtifactFile.readSecurely` stays separate: the
/// authorization kernel carries stricter per-call checks.
public enum SecureLocalFile {
    public struct Error: Swift.Error, Equatable, Sendable, LocalizedError {
        public let message: String
        public init(_ message: String) { self.message = message }
        public var errorDescription: String? { message }
    }

    /// Creates the file 0600 and publishes it with `rename`; writing then
    /// narrowing would expose it under the umask first.
    public static func writePrivate(_ data: Data, to path: String) throws {
        guard path.hasPrefix("/") else {
            throw Error("Private file path must be absolute: \(path)")
        }
        let url = URL(fileURLWithPath: path)
        let directory = url.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        } catch {
            throw Error("Could not create the protected directory at \(directory.path)")
        }
        // An already-existing directory keeps its own mode, so narrow it too.
        try? FileManager.default.setAttributes(
            [.posixPermissions: NSNumber(value: Int16(0o700))], ofItemAtPath: directory.path
        )
        try publishPrivate(data, at: path, replacingExisting: true)
    }

    /// Leaves the containing directory's mode alone. Returns `false` when
    /// `replacingExisting` is false and `path` is already occupied.
    @discardableResult
    public static func publishPrivate(
        _ data: Data,
        at path: String,
        replacingExisting: Bool
    ) throws -> Bool {
        guard path.hasPrefix("/") else {
            throw Error("Private file path must be absolute: \(path)")
        }
        let url = URL(fileURLWithPath: path)
        let temporary = url.deletingLastPathComponent().appendingPathComponent(
            ".\(url.lastPathComponent).\(UUID().uuidString.lowercased())"
        )
        guard createSynced(data, at: temporary.path) else {
            throw Error("Could not create the protected file at \(path)")
        }
        // RENAME_EXCL refuses atomically; an exists-check would race another writer.
        let published = replacingExisting
            ? rename(temporary.path, path)
            : renamex_np(temporary.path, path, UInt32(RENAME_EXCL))
        if published == 0 { return true }
        let failure = errno
        try? FileManager.default.removeItem(at: temporary)
        if !replacingExisting, failure == EEXIST { return false }
        throw Error("Could not atomically publish the protected file at \(path)")
    }

    /// Born 0600 rather than narrowed later; `fchmod` also overrides a stricter umask.
    /// Removes what it created on any failure.
    private static func createSynced(_ data: Data, at path: String) -> Bool {
        let descriptor = open(path, O_CREAT | O_EXCL | O_NOFOLLOW | O_WRONLY | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else { return false }
        let written = fchmod(descriptor, S_IRUSR | S_IWUSR) == 0
            && data.withUnsafeBytes { bytes in
                var offset = 0
                while offset < bytes.count {
                    let count = write(descriptor, bytes.baseAddress! + offset, bytes.count - offset)
                    if count < 0, errno == EINTR { continue }
                    guard count > 0 else { return false }
                    offset += count
                }
                return true
            }
            && fsync(descriptor) == 0
        guard close(descriptor) == 0, written else {
            unlink(path)
            return false
        }
        return true
    }

    /// Reused files keep their existing mode, so adoption narrows them to 0600.
    /// `fchmod` on the checked `O_NOFOLLOW` descriptor keeps the path from being swapped in between.
    @discardableResult
    public static func adoptExistingPrivateFile(at path: String, subject: String) throws -> Bool {
        guard path.hasPrefix("/") else {
            throw Error("\(subject) path must be absolute: \(path)")
        }
        let descriptor = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        if descriptor < 0, errno == ENOENT { return false }
        guard descriptor >= 0 else {
            throw Error("\(subject) must be an accessible non-symlink file")
        }
        defer { close(descriptor) }

        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG else {
            throw Error("\(subject) must be a regular file")
        }
        guard metadata.st_uid == geteuid() else {
            throw Error("\(subject) must be owned by the current user")
        }
        if metadata.st_mode & (S_IRWXG | S_IRWXO) != 0 {
            guard fchmod(descriptor, S_IRUSR | S_IWUSR) == 0 else {
                throw Error("\(subject) could not be narrowed to 0600 at \(path)")
            }
        }
        return true
    }

    /// `followsSymlink` is only for an operator-chosen path that the tools and
    /// hashes consuming it follow too.
    public static func readBoundedRegularFile(
        at path: String,
        maximumBytes: Int,
        requiresPrivateOwnership: Bool = false,
        followsSymlink: Bool = false,
        subject: String
    ) throws -> Data {
        guard let data = try readBoundedRegularFileIfPresent(
            at: path,
            maximumBytes: maximumBytes,
            requiresPrivateOwnership: requiresPrivateOwnership,
            followsSymlink: followsSymlink,
            subject: subject
        ) else {
            throw Error("\(subject) does not exist at \(path)")
        }
        return data
    }

    public static func readBoundedRegularFileIfPresent(
        at path: String,
        maximumBytes: Int,
        requiresPrivateOwnership: Bool = false,
        followsSymlink: Bool = false,
        subject: String
    ) throws -> Data? {
        guard path.hasPrefix("/") else {
            throw Error("\(subject) path must be absolute: \(path)")
        }
        let descriptor = open(path, O_RDONLY | O_CLOEXEC | O_NONBLOCK | (followsSymlink ? 0 : O_NOFOLLOW))
        if descriptor < 0, errno == ENOENT { return nil }
        guard descriptor >= 0 else {
            throw Error("\(subject) must be an accessible \(followsSymlink ? "" : "non-symlink ")file")
        }
        defer { close(descriptor) }

        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0,
              metadata.st_mode & S_IFMT == S_IFREG,
              metadata.st_size >= 0,
              metadata.st_size <= maximumBytes
        else {
            throw Error("\(subject) must be a bounded regular file")
        }
        if requiresPrivateOwnership {
            guard metadata.st_uid == geteuid(),
                  metadata.st_mode & (S_IRWXG | S_IRWXO) == 0
            else {
                throw Error("\(subject) must be a current-user-owned 0600 file")
            }
        }

        var data = Data()
        var buffer = [UInt8](repeating: 0, count: min(64 * 1_024, max(1, maximumBytes + 1)))
        while data.count <= maximumBytes {
            let remaining = maximumBytes + 1 - data.count
            let requested = min(buffer.count, remaining)
            let count = buffer.withUnsafeMutableBytes { raw in
                read(descriptor, raw.baseAddress, requested)
            }
            if count == 0 { break }
            guard count > 0 else {
                throw Error("\(subject) could not be read")
            }
            data.append(contentsOf: buffer[0..<count])
        }
        guard data.count <= maximumBytes else {
            throw Error("\(subject) exceeds its \(maximumBytes) byte bound")
        }
        return data
    }
}
