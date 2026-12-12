import Foundation

public struct DistributionBuilder {
    public let root: URL
    public init(root: URL) { self.root = root }

    public func run(scratch: URL, output: URL, signingIdentity: String? = nil) throws {
        if let signingIdentity {
            try DevelopmentIO.require(signingIdentity.range(of: #"\A[0-9A-Fa-f]{40}\z"#, options: .regularExpression) != nil,
                "Developer ID signing requires the full certificate fingerprint")
        }
        try Self.requireExternalNew(output, root: root)
        let scratchPath = try DevelopmentIO.canonicalPath(scratch), sourcePath = try DevelopmentIO.canonicalPath(root)
        try DevelopmentIO.require(!scratchPath.hasPrefix(sourcePath + "/") && scratchPath != sourcePath, "Build scratch path must be outside source tree")
        try CatalogGenerator(root: root).run(check: true)
        let build = ["build", "--package-path", root.path, "--scratch-path", scratch.path, "--configuration", "release", "--product", "pellar", "--disable-automatic-resolution", "-Xswiftc", "-Osize"]
        _ = try DevelopmentIO.command("/usr/bin/swift", build)
        let path = try DevelopmentIO.command("/usr/bin/swift", build + ["--show-bin-path"])
        let productPath = String(decoding: path.output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        try DevelopmentIO.require(productPath.hasPrefix("/"), "SwiftPM reported invalid product path")
        try DevelopmentIO.temporary { temporary in
            let binary = temporary.appendingPathComponent("pellar")
            try Self.copy(URL(fileURLWithPath: productPath).appendingPathComponent("pellar"), binary)
            _ = try DevelopmentIO.command("/usr/bin/strip", ["-S", "-x", binary.path])
            let signing = try Self.sign(binary, identity: signingIdentity)
            let version = try Self.offline(binary: binary, arguments: ["version"])
            guard let versionName = version["version"] as? String, version["tool"] as? String == "pellar" else { throw DevelopmentError("Executable identity mismatch") }
            try DevelopmentIO.require(versionName.range(of: "^[0-9A-Za-z.+-]+$", options: .regularExpression) != nil, "Invalid release version")
            if signingIdentity != nil {
                let changelog = try DevelopmentIO.read(root.appendingPathComponent("CHANGELOG.md"))
                if !Self.hasReleaseDate(String(decoding: changelog, as: UTF8.self), version: versionName) {
                    FileHandle.standardError.write(Data("warning: Before publishing, date the first CHANGELOG.md entry as ## \(versionName) (YYYY-MM-DD) and rebuild the package.\n".utf8))
                }
            }
            let summary = try Self.offline(binary: binary, arguments: ["api", "summary"])
            let source = try DevelopmentIO.object(DevelopmentIO.read(root.appendingPathComponent("Sources/PellarCore/Resources/OfficialAPI/coverage.json")))
            try DevelopmentIO.require(summary["credentialAccess"] as? Bool == false && summary["networkRequests"] as? Bool == false && (summary["official"] as? NSDictionary)?.isEqual(to: source["metadata"] as? [String: Any] ?? [:]) == true, "Packaged catalog differs from source or claims external access")
            let architecture = String(decoding: try DevelopmentIO.command("/usr/bin/lipo", ["-archs", binary.path]).output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            try DevelopmentIO.require(["arm64", "x86_64"].contains(architecture), "Unexpected executable architecture")
            try assemble(binary: binary, output: output, name: "pellar-\(versionName)-darwin-\(architecture)",
                         official: summary["official"] ?? [:], signing: signing)
        }
    }

    static func hasReleaseDate(_ changelog: String, version: String) -> Bool {
        let heading = changelog.split(whereSeparator: \.isNewline).first { $0.hasPrefix("## ") }
        let format = Date.ISO8601FormatStyle().year().month().day()
        guard let match = heading?.wholeMatch(of: /## ([0-9]+\.[0-9]+\.[0-9]+) \(([0-9]{4}-[0-9]{2}-[0-9]{2})\)/),
              match.1 == version, let day = try? format.parse(String(match.2)) else { return false }
        return format.format(day) == match.2
    }

    private static func sign(_ binary: URL, identity: String?) throws -> String {
        let identifier = "com.liuzhekan.Pellar"
        let options = identity == nil ? ["--timestamp=none"] : ["--options", "runtime", "--timestamp"]
        _ = try DevelopmentIO.command("/usr/bin/codesign",
            ["--force", "--identifier", identifier, "--sign", identity ?? "-"] + options + [binary.path])
        _ = try DevelopmentIO.command("/usr/bin/codesign", ["--verify", "--strict", binary.path])
        guard identity != nil else { return "ad-hoc; not Developer ID signed or notarized" }
        let requirement = "=anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"
        _ = try DevelopmentIO.command("/usr/bin/codesign", ["--verify", "--strict", "-R", requirement, binary.path])
        let details = try DevelopmentIO.command("/usr/bin/codesign", ["--display", "--verbose=2", binary.path])
        let lines = String(decoding: details.error, as: UTF8.self).split(separator: "\n")
        try DevelopmentIO.require(lines.contains("Identifier=\(identifier)") && lines.contains { $0.hasPrefix("Timestamp=") }
            && lines.contains { $0.hasPrefix("CodeDirectory ") && $0.contains("(runtime)") },
            "Developer ID signature is missing the expected identifier, secure timestamp or hardened runtime")
        return "Developer ID Application; hardened runtime; secure timestamp; notarization not performed"
    }

    static func requireExternalNew(_ output: URL, root: URL) throws {
        let normalized = try DevelopmentIO.canonicalPath(output), source = try DevelopmentIO.canonicalPath(root)
        try DevelopmentIO.require(output.path.hasPrefix("/") && normalized != source && !normalized.hasPrefix(source + "/") && !FileManager.default.fileExists(atPath: output.path), "Output must be new and outside source tree")
        try DevelopmentIO.require((try? output.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true, "Output must not be a symlink")
    }
    static func copy(_ source: URL, _ destination: URL) throws {
        try DevelopmentIO.require(!["p8", "pem", "key"].contains(source.pathExtension.lowercased()), "Private-key files cannot be distribution inputs")
        _ = try DevelopmentIO.read(source, maximum: 256 * 1024 * 1024)
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: source, to: destination)
    }
    static func offline(binary: URL, arguments: [String]) throws -> [String: Any] {
        let result = try DevelopmentIO.command(binary.path, arguments + ["--json"], environment: ["PATH": "/usr/bin:/bin"])
        let envelope = try DevelopmentIO.object(result.output)
        guard envelope["ok"] as? Bool == true, let data = envelope["data"] as? [String: Any] else { throw DevelopmentError("Offline binary smoke failed") }
        return data
    }

    func assemble(binary: URL, output: URL, name: String, official: Any,
                  signing: String = "ad-hoc; not Developer ID signed or notarized") throws {
        try Self.requireExternalNew(output, root: root)
        try DevelopmentIO.require(name.range(of: "^pellar-[0-9A-Za-z.+-]+-darwin-(arm64|x86_64)$", options: .regularExpression) != nil, "Invalid distribution name")
        let parent = output.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let staging = parent.appendingPathComponent(".pellar-release-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: staging) }
        let product = staging.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: product, withIntermediateDirectories: false)
        try Self.copy(binary, product.appendingPathComponent("pellar"))
        for name in ["LICENSE", "NOTICE", "THIRD_PARTY_NOTICES.md", "README.md", "README.zh-Hans.md", "INSTALL.md", "SECURITY.md", "CHANGELOG.md"] { try Self.copy(root.appendingPathComponent(name), product.appendingPathComponent(name)) }
        for directory in ["THIRD_PARTY_LICENSES", "Skills", "docs", "Examples"] {
            let source = root.appendingPathComponent(directory)
            for file in try DevelopmentIO.files(source) {
                let relative = try DevelopmentIO.relativePath(file, inside: root)
                try Self.copy(file, product.appendingPathComponent(relative))
            }
        }
        let files = try Self.fingerprints(product)
        let archive = staging.appendingPathComponent(name + ".tar.gz")
        _ = try DevelopmentIO.command("/usr/bin/tar", [
            "--no-xattrs", "--no-mac-metadata", "--no-acls", "--no-fflags",
            "--uid", "0", "--gid", "0", "--uname", "root", "--gname", "root",
            "-czf", archive.path, "-C", staging.path, name,
        ], environment: ["PATH": "/usr/bin:/bin", "COPYFILE_DISABLE": "1"])
        let archiveData = try DevelopmentIO.read(archive, maximum: 256 * 1024 * 1024), archiveHash = DevelopmentIO.hash(archiveData)
        let git = try DevelopmentIO.command("/usr/bin/git", ["-C", root.path, "rev-parse", "HEAD"], check: false)
        let status = try DevelopmentIO.command("/usr/bin/git", ["-C", root.path, "status", "--porcelain"], check: false)
        let lock = try DevelopmentIO.object(DevelopmentIO.read(root.appendingPathComponent("Vendor/apple-openapi-lock.json")))
        let manifest: [String: Any] = ["schemaVersion": "pellar/1.0.0", "name": name,
            "sourceCommit": git.status == 0 ? String(decoding: git.output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) as Any : NSNull(),
            "sourceDirty": status.status == 0 ? !status.output.isEmpty as Any : NSNull(),
            "files": files, "archive": ["name": archive.lastPathComponent, "bytes": archiveData.count, "sha256": archiveHash],
            "official": official, "specificationLock": lock, "specMode": "on_demand", "firstPartyLicense": "Apache-2.0",
            "signing": signing, "publicationCleared": false, "realASCValidation": false]
        try DevelopmentIO.write(DevelopmentIO.json(manifest), staging.appendingPathComponent("manifest.json"))
        try DevelopmentIO.write(Data("\(archiveHash)  \(archive.lastPathComponent)\n".utf8), staging.appendingPathComponent("SHA256SUMS"))
        try Self.verify(distribution: product)
        try FileManager.default.moveItem(at: staging, to: output)
    }

    static func fingerprints(_ root: URL) throws -> [String: [String: Any]] {
        var result: [String: [String: Any]] = [:]
        for file in try DevelopmentIO.files(root) {
            let raw = try DevelopmentIO.read(file, maximum: 256 * 1024 * 1024)
            result[try DevelopmentIO.relativePath(file, inside: root)] = ["bytes": raw.count, "sha256": DevelopmentIO.hash(raw)]
        }
        return result
    }
    public static func verify(distribution: URL) throws {
        try DevelopmentIO.require((try distribution.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])).isDirectory == true && distribution.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true, "Expected regular distribution directory")
        let manifest = try DevelopmentIO.object(DevelopmentIO.read(distribution.deletingLastPathComponent().appendingPathComponent("manifest.json"), maximum: 8 * 1024 * 1024))
        guard manifest["schemaVersion"] as? String == "pellar/1.0.0", manifest["name"] as? String == distribution.lastPathComponent, let expected = manifest["files"] as? [String: [String: Any]], expected["pellar"] != nil else { throw DevelopmentError("Invalid distribution manifest") }
        for name in expected.keys {
            let components = name.split(separator: "/", omittingEmptySubsequences: false)
            try DevelopmentIO.require(!name.hasPrefix("/") && !components.contains("..") && !components.contains(".") && !components.contains("") && !name.contains("\\"), "Manifest path escapes distribution")
        }
        let actual = try fingerprints(distribution)
        try DevelopmentIO.require(NSDictionary(dictionary: actual).isEqual(to: expected), "Distribution contains extra, missing, changed or special files")
    }
}
