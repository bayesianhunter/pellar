import CryptoKit
import Darwin
import Foundation
public protocol ReleaseJournalFileSystem: Sendable {
    func readIfPresent(at url: URL) throws -> Data?
    func compareAndSwap(at url: URL, expected: Data?, replacement: Data) throws
}

public struct LocalReleaseJournalFileSystem: ReleaseJournalFileSystem {
    private let maximumReadBytes: Int
    private let requiresPrivateOwnership: Bool
    /// The defaults are the release journal's read policy. Material ledgers opt
    /// into a smaller bound and a private-owner read.
    public init(
        maximumReadBytes: Int = ReleaseRecordArchive.maximumRecordBytes,
        requiresPrivateOwnership: Bool = false
    ) {
        self.maximumReadBytes = maximumReadBytes
        self.requiresPrivateOwnership = requiresPrivateOwnership
    }

    public func readIfPresent(at url: URL) throws -> Data? {
        try SecureLocalFile.readBoundedRegularFileIfPresent(at: url.path,
            maximumBytes: maximumReadBytes, requiresPrivateOwnership: requiresPrivateOwnership,
            subject: "Protected journal")
    }

    public func compareAndSwap(at url: URL, expected: Data?, replacement: Data) throws {
        let lockURL = url.appendingPathExtension("lock")
        let descriptor = open(lockURL.path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else {
            throw ReleaseJournalError(issues: ["could not open journal lock at \(lockURL.path)"])
        }
        defer { close(descriptor) }
        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0,
              metadata.st_mode & S_IFMT == S_IFREG, metadata.st_uid == geteuid(),
              !requiresPrivateOwnership || metadata.st_mode & 0o077 == 0 else {
            throw ReleaseJournalError(issues: ["journal lock must be a private current-user-owned regular file"])
        }
        guard flock(descriptor, LOCK_EX) == 0 else {
            throw ReleaseJournalError(issues: ["could not lock journal at \(url.path)"])
        }
        defer { flock(descriptor, LOCK_UN) }

        let current = try readIfPresent(at: url)
        guard current == expected else {
            throw ReleaseJournalError(issues: [
                "journal changed concurrently at \(url.path); reload before appending"
            ], fault: .conflict)
        }
        let staged = url.deletingLastPathComponent().appendingPathComponent(
            ".\(url.lastPathComponent).\(UUID().uuidString).tmp"
        )
        defer { try? FileManager.default.removeItem(at: staged) }
        let stagedDescriptor = open(
            staged.path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, S_IRUSR | S_IWUSR
        )
        guard stagedDescriptor >= 0 else {
            throw ReleaseJournalError(issues: [
                "could not create staged journal at \(staged.path)"
            ])
        }
        do {
            try replacement.withUnsafeBytes { bytes in
                var written = 0
                while written < bytes.count {
                    let count = Darwin.write(
                        stagedDescriptor,
                        bytes.baseAddress!.advanced(by: written),
                        bytes.count - written
                    )
                    if count < 0, errno == EINTR { continue }
                    guard count > 0 else {
                        throw ReleaseJournalError(issues: [
                            "could not write staged journal at \(staged.path)"
                        ])
                    }
                    written += count
                }
            }
            try Self.syncFile(stagedDescriptor, label: staged.path)
        } catch {
            close(stagedDescriptor)
            throw error
        }
        guard close(stagedDescriptor) == 0 else {
            throw ReleaseJournalError(issues: [
                "could not close staged journal at \(staged.path)"
            ])
        }
        guard rename(staged.path, url.path) == 0 else {
            throw ReleaseJournalError(issues: ["could not atomically persist journal at \(url.path)"])
        }
        let parent = url.deletingLastPathComponent()
        let parentDescriptor = open(parent.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard parentDescriptor >= 0 else {
            throw ReleaseJournalError(issues: [
                "journal was replaced but its parent directory could not be opened for sync at \(parent.path)"
            ])
        }
        defer { close(parentDescriptor) }
        guard fsync(parentDescriptor) == 0 else {
            throw ReleaseJournalError(issues: [
                "journal was replaced but its parent directory could not be synced at \(parent.path)"
            ])
        }
    }

    private static func syncFile(_ descriptor: Int32, label: String) throws {
        // F_FULLFSYNC asks Darwin to flush through the drive cache. Some
        // filesystems do not support it, in which case fsync remains the
        // strongest available durability primitive.
        if fcntl(descriptor, F_FULLFSYNC) == 0 { return }
        guard errno == EINVAL || errno == ENOTSUP else {
            throw ReleaseJournalError(issues: ["could not fully sync journal at \(label)"])
        }
        guard fsync(descriptor) == 0 else {
            throw ReleaseJournalError(issues: ["could not sync journal at \(label)"])
        }
    }
}
