import CryptoKit
import CoreFoundation
import Foundation
public enum ArtifactHashing {
    public static func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1024 * 1024), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Internal symlinks hash by root-relative target; dangling or escaping ones,
    /// and enumeration errors, fail rather than produce a partial hash.
    public static func sha256Tree(
        of root: URL,
        enumerator: any ArtifactTreeEnumerating = LocalArtifactTreeEnumerator()
    ) throws -> String {
        let rootResolved = root.standardizedFileURL.resolvingSymlinksInPath()
        let rootPrefix = rootResolved.path.hasSuffix("/")
            ? rootResolved.path : rootResolved.path + "/"
        var entries = try enumerator.entries(at: root)
        entries.sort { $0.relativePath < $1.relativePath }
        var hasher = SHA256()
        for entry in entries {
            switch entry.kind {
            case .regularFile:
                let digest = try sha256(of: entry.url)
                hasher.update(
                    data: Data(
                        "file:\(entry.relativePath.utf8.count):\(entry.relativePath)\n\(digest)\n".utf8
                    )
                )
            case .symbolicLink(let rawDestination):
                let target = URL(
                    fileURLWithPath: rawDestination,
                    relativeTo: entry.url.deletingLastPathComponent()
                ).standardizedFileURL.resolvingSymlinksInPath()
                guard (target.path == rootResolved.path || target.path.hasPrefix(rootPrefix)),
                    FileManager.default.fileExists(atPath: target.path)
                else {
                    throw ReleasePlanValidationError(issues: [
                        "artifact symlink escapes root or is dangling at \(entry.relativePath)"
                    ])
                }
                let relativeTarget = target.path == rootResolved.path
                    ? "." : String(target.path.dropFirst(rootPrefix.count))
                hasher.update(
                    data: Data(
                        "symlink:\(entry.relativePath.utf8.count):\(entry.relativePath)\n\(relativeTarget.utf8.count):\(relativeTarget)\n".utf8
                    )
                )
            }
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
