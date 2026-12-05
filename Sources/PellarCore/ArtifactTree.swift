import CryptoKit
import CoreFoundation
import Foundation
public struct ArtifactTreeEntry: Equatable, Sendable {
    public enum Kind: Equatable, Sendable { case regularFile, symbolicLink(destination: String) }

    public let relativePath: String
    public let url: URL
    public let kind: Kind

    public init(relativePath: String, url: URL, kind: Kind) {
        self.relativePath = relativePath
        self.url = url
        self.kind = kind
    }
}

public protocol ArtifactTreeEnumerating: Sendable {
    func entries(at root: URL) throws -> [ArtifactTreeEntry]
}

public struct LocalArtifactTreeEnumerator: ArtifactTreeEnumerating, Sendable {
    public init() {}

    public func entries(at root: URL) throws -> [ArtifactTreeEntry] {
        let keys: [URLResourceKey] = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey]
        var enumerationError: Error?
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: keys,
            options: [],
            errorHandler: { _, error in
                enumerationError = error
                return false
            }
        ) else {
            throw ReleasePlanValidationError(issues: [
                "could not enumerate artifact directory at \(root.path)"
            ])
        }
        let prefix = root.standardizedFileURL.path.hasSuffix("/")
            ? root.standardizedFileURL.path : root.standardizedFileURL.path + "/"
        var entries: [ArtifactTreeEntry] = []
        for case let rawURL as URL in enumerator {
            let url = rawURL.standardizedFileURL
            let values = try url.resourceValues(forKeys: Set(keys))
            guard url.path.hasPrefix(prefix) else {
                throw ReleasePlanValidationError(issues: [
                    "artifact enumerator escaped root at \(url.path)"
                ])
            }
            let relative = String(url.path.dropFirst(prefix.count))
            if values.isSymbolicLink == true {
                let destination = try FileManager.default.destinationOfSymbolicLink(atPath: url.path)
                entries.append(
                    ArtifactTreeEntry(
                        relativePath: relative,
                        url: url,
                        kind: .symbolicLink(destination: destination)
                    )
                )
            } else if values.isRegularFile == true {
                entries.append(
                    ArtifactTreeEntry(relativePath: relative, url: url, kind: .regularFile)
                )
            }
        }
        if let enumerationError {
            throw ReleasePlanValidationError(issues: [
                "artifact directory enumeration failed: \(enumerationError.localizedDescription)"
            ])
        }
        return entries
    }
}
