import CryptoKit
import PellarCore
import Foundation

/// Registered project policy, independent of machine-specific absolute paths.
/// Configuration content is pinned in the reviewed registry, never copied into
/// a plan or a command line. Rechecked immediately before each Xcode command.
public struct XcodeBuildOverrides: Codable, Equatable, Sendable {
    public struct ConfigurationFile: Codable, Equatable, Sendable {
        public let path: String
        public let sha256: String
        public init(path: String, sha256: String) {
            self.path = path
            self.sha256 = sha256
        }
    }

    public let derivedDataPath: String?
    public let clonedSourcePackagesDirPath: String?
    public let packageCachePath: String?
    public let configurationFile: ConfigurationFile?

    public init(
        derivedDataPath: String? = nil, clonedSourcePackagesDirPath: String? = nil, packageCachePath: String? = nil,
        configurationFile: ConfigurationFile? = nil
    ) {
        self.derivedDataPath = derivedDataPath
        self.clonedSourcePackagesDirPath = clonedSourcePackagesDirPath
        self.packageCachePath = packageCachePath
        self.configurationFile = configurationFile
    }

    public func arguments(in checkout: String) throws -> [String] {
        try resolved(in: checkout).arguments
    }

    private func resolved(in checkout: String) throws -> (arguments: [String], configuration: String?) {
        let root = URL(fileURLWithPath: checkout).standardizedFileURL.resolvingSymlinksInPath()
        func resolve(_ relative: String, beneath root: URL) throws -> URL {
            let parts = relative.split(separator: "/", omittingEmptySubsequences: false)
            guard !relative.hasPrefix("/"), !parts.isEmpty,
                  parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
                throw CommandBoundaryError(issues: ["Xcode override paths must be normalized relative paths"])
            }
            // Foundation may leave a symlinked ancestor unresolved when the
            // final cache directory does not exist yet. Check each component.
            var cursor = root
            for part in parts {
                cursor.appendPathComponent(String(part))
                guard (try? FileManager.default.destinationOfSymbolicLink(atPath: cursor.path)) == nil else {
                    throw CommandBoundaryError(issues: ["Xcode override paths cannot traverse symlinks"])
                }
            }
            let result = cursor
            guard result.path.hasPrefix(root.path + "/") else {
                throw CommandBoundaryError(issues: ["Xcode override path escapes its registered root"])
            }
            return result
        }
        let derived: URL
        if let derivedDataPath {
            derived = try resolve(derivedDataPath, beneath: root)
        } else {
            let identity = try CanonicalJSON.sha256(of: root.path)
            let parent = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Developer/Xcode/DerivedData")
            derived = try resolve("Pellar-" + identity, beneath: parent)
        }
        let packages = try clonedSourcePackagesDirPath.map { try resolve($0, beneath: root) }
            ?? resolve("SourcePackages", beneath: derived)
        let cachePath = packageCachePath ?? "~/Library/Caches/org.swift.swiftpm"
        let prefix = "~/Library/Caches/"
        let cache: URL
        if cachePath.hasPrefix(prefix) {
            let caches = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches")
            cache = try resolve(String(cachePath.dropFirst(prefix.count)), beneath: caches)
        } else {
            guard !cachePath.hasPrefix("~") else {
                throw CommandBoundaryError(issues: ["User package caches must be below ~/Library/Caches/"])
            }
            cache = try resolve(cachePath, beneath: root)
        }
        var arguments = ["-derivedDataPath", derived.path,
                         "-clonedSourcePackagesDirPath", packages.path,
                         "-packageCachePath", cache.path]
        if let configurationFile {
            let file = try resolve(configurationFile.path, beneath: root)
            guard let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize, size < Int.max else {
                throw CommandBoundaryError(issues: ["Xcode configuration must be a readable file"])
            }
            let bytes: Data
            do {
                bytes = try SecureLocalFile.readBoundedRegularFile(at: file.path, maximumBytes: size,
                    requiresPrivateOwnership: true, subject: "Pinned Xcode configuration")
            } catch let error as SecureLocalFile.Error {
                throw CommandBoundaryError(issues: [error.message])
            }
            guard SHA256.hash(data: bytes).map({ String(format: "%02x", $0) }).joined() == configurationFile.sha256,
                  let text = String(data: bytes, encoding: .utf8) else {
                throw CommandBoundaryError(issues: ["Xcode configuration must match its registered SHA-256 and contain UTF-8 text"])
            }
            guard !text.split(whereSeparator: \.isNewline).contains(where: {
                $0.trimmingCharacters(in: .whitespaces).hasPrefix("#include")
            }) else {
                throw CommandBoundaryError(issues: ["Pinned Xcode configuration must be self-contained; includes are not permitted"])
            }
            arguments += ["-xcconfig", file.path]
            return (arguments, text)
        }
        return (arguments, nil)
    }

    /// Every assignment in the owner-only configuration may carry a credential.
    public func sensitiveValues(in checkout: String) throws -> [String] {
        guard let text = try resolved(in: checkout).configuration else { return [] }
        let joined = text.replacingOccurrences(of: #"\\\r?\n"#, with: " ", options: .regularExpression)
        return joined.split(whereSeparator: \.isNewline).flatMap { line -> [String] in
            guard let assignment = line.prefixMatch(of: #/^\s*[\w.-]+(?:\[[^\]]*\])*\s*=\s*/#) else { return [] }
            let raw = line[assignment.range.upperBound...]
            let comment = raw.firstMatch(of: #/[ \t]+\/\//#)?.range.lowerBound
            let compactComment = raw.range(of: "//")?.lowerBound
            return [raw, raw[..<(comment ?? raw.endIndex)], raw[..<(compactComment ?? raw.endIndex)]].flatMap { expression in
                let value = expression.trimmingCharacters(in: .whitespaces)
                let unquoted = value.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
                return [value, unquoted.replacingOccurrences(of: "$()", with: "")]
            }
        }
    }
}
