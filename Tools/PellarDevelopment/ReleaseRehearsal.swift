import Darwin
import Foundation

public enum ReleaseRehearsal {
    private static let privateComponents: Set<String> = ["Private", "local", ".agents", ".codex", ".git"]
    private static let gitEnvironment = [
        "PATH": "/usr/bin:/bin", "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null",
    ]

    public static let reportName = "rehearsal.json"
    public static let pendingSignedReportName = "rehearsal.pending.json"

    public struct SourceAuthor {
        let name: String
        let email: String

        public init(name: String, email: String) throws {
            try DevelopmentIO.require(!name.isEmpty && name == name.trimmingCharacters(in: .whitespacesAndNewlines)
                && !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
                && !name.contains("<") && !name.contains(">"),
                "The public source author name must be a single nonempty Git name")
            try DevelopmentIO.require(
                email.range(of: #"\A[A-Za-z0-9.!#$%&'*+/=?^_\x60{|}~-]+@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+\z"#,
                            options: .regularExpression) != nil,
                "The public source author email must be an explicit email address")
            self.name = name
            self.email = email
        }
    }

    private static func git(
        _ arguments: [String], at root: URL, environment: [String: String] = gitEnvironment
    ) throws -> Data {
        try DevelopmentIO.command("/usr/bin/git", [
            "-c", "core.hooksPath=/dev/null", "-c", "commit.gpgsign=false",
            // Detached auto-maintenance repacks the export while it is being checked.
            "-c", "maintenance.auto=false", "-c", "gc.auto=0",
        ] + arguments, directory: root, environment: environment).output
    }

    private static func gitText(_ arguments: [String], at root: URL) throws -> String {
        String(decoding: try git(arguments, at: root), as: UTF8.self).trimmingCharacters(in: .newlines)
    }

    private static func projection(root: URL, commit: String, allowlist: [String]? = nil) throws -> [String: String] {
        let entries = try git(["ls-tree", "-r", "-z", "--full-tree", commit], at: root)
        var files: [String: String] = [:]
        for entry in entries.split(separator: 0) {
            guard let record = String(bytes: entry, encoding: .utf8), let tab = record.firstIndex(of: "\t") else {
                throw DevelopmentError("Invalid source tree entry")
            }
            let path = String(record[record.index(after: tab)...])
            let components = path.split(separator: "/", omittingEmptySubsequences: false)
            if let allowlist {
                guard privateComponents.isDisjoint(with: components.map(String.init)),
                      allowlist.contains(where: { fnmatch($0, path, 0) == 0 }) else { continue }
            }
            let header = record[..<tab].split(separator: " ")
            try DevelopmentIO.require(header.count == 3 && header[1] == "blob" && ["100644", "100755"].contains(String(header[0]))
                && components.allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
                && !path.contains("\n") && !path.contains("\r") && !path.contains("\\")
                && !["p8", "pem", "key", "p12"].contains(URL(fileURLWithPath: path).pathExtension.lowercased()),
                "Unsafe file in the public source: \(path)")
            files[path] = String(record[..<tab])
        }
        return files
    }

    static func prepareSource(root: URL, commit: String, output: URL, author: SourceAuthor)
        throws -> (source: URL, publicCommit: String) {
        try DevelopmentIO.require(commit.range(of: "^[0-9a-f]{40}$", options: .regularExpression) != nil,
                                  "Rehearsal requires the full, frozen Git commit SHA")
        let actual = try gitText(["rev-parse", "--verify", commit + "^{commit}"], at: root)
        try DevelopmentIO.require(actual == commit, "Rehearsal source does not resolve to the requested commit")
        let manifest = try gitText(["show", commit + ":Private/tools/public-files"], at: root)
        let allowlist = manifest.split(whereSeparator: \.isNewline).filter { !$0.hasPrefix("#") }.map(String.init)
        let expected = try projection(root: root, commit: commit, allowlist: allowlist)
        try DevelopmentIO.require(!expected.isEmpty, "The public source is empty")

        let source = output.appendingPathComponent("public-source")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
        try DevelopmentIO.temporary { staging in
            let archive = staging.appendingPathComponent("projection.tar.gz")
            _ = try git(["--literal-pathspecs", "archive", "--format=tar.gz", "--output=" + archive.path, commit, "--"]
                        + expected.keys.sorted(), at: root)
            _ = try DevelopmentIO.command("/usr/bin/tar", ["-xzf", archive.path, "-C", source.path])
        }
        _ = try git(["init", "--quiet", "--template=", "-b", "main"], at: source)
        _ = try git(["add", "--force", "--all", "."], at: source)
        let timestamp = "\(Int(Date().timeIntervalSince1970)) +0000"
        let commitEnvironment = gitEnvironment.merging([
            "GIT_AUTHOR_NAME": author.name, "GIT_AUTHOR_EMAIL": author.email, "GIT_AUTHOR_DATE": timestamp,
            "GIT_COMMITTER_NAME": author.name, "GIT_COMMITTER_EMAIL": author.email, "GIT_COMMITTER_DATE": timestamp,
        ]) { _, explicit in explicit }
        _ = try git(["commit", "--quiet", "-m", "Prepare Pellar public source candidate"],
                    at: source, environment: commitEnvironment)
        let publicCommit = try gitText(["rev-parse", "HEAD"], at: source)
        let projected = try projection(root: source, commit: publicCommit)
        try DevelopmentIO.require(projected == expected &&
            (try DevelopmentIO.files(source, skippingDirectory: ".git").count) == expected.count,
            "The exported public source differs from the selected tree")
        _ = try git(["bundle", "create", output.appendingPathComponent("public-source.bundle").path, "main", "HEAD"], at: source)
        let archive = output.appendingPathComponent("public-source.tar.gz")
        _ = try git(["archive", "--format=tar.gz", "--output=" + archive.path, "HEAD"], at: source)
        return (source, publicCommit)
    }

    public static func run(root: URL, commit: String, output: URL, author: SourceAuthor,
                           brew: URL?, verifier: URL, signingIdentity: String? = nil) throws {
        try DistributionBuilder.requireExternalNew(output, root: root)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let (source, publicCommit) = try prepareSource(root: root, commit: commit, output: output, author: author)
        try DevelopmentChecks.run(root: source)
        try DevelopmentIO.temporary { scratch in
            try verifyCandidate(source: source, commit: commit, publicCommit: publicCommit,
                                output: output, scratch: scratch, brew: brew, verifier: verifier, signingIdentity: signingIdentity)
        }
    }

    static func verifyPackagedSkill(_ reportedPath: String?, in product: URL) throws {
        let expected = try DevelopmentIO.canonicalPath(product.appendingPathComponent("Skills/pellar/SKILL.md"))
        guard let reportedPath, reportedPath.hasPrefix("/"),
              try DevelopmentIO.canonicalPath(URL(fileURLWithPath: reportedPath)) == expected else {
            throw DevelopmentError("Standalone CLI did not resolve its packaged skill")
        }
    }

    private static func verifyCandidate(source: URL, commit: String, publicCommit: String,
                                        output: URL, scratch: URL, brew: URL?, verifier: URL, signingIdentity: String?) throws {
        let distribution = output.appendingPathComponent("distribution")
        try DistributionBuilder(root: source).run(scratch: scratch, output: distribution, signingIdentity: signingIdentity)
        let manifest = try DevelopmentIO.object(DevelopmentIO.read(distribution.appendingPathComponent("manifest.json")))
        guard let name = manifest["name"] as? String, manifest["sourceCommit"] as? String == publicCommit,
              manifest["sourceDirty"] as? Bool == false else {
            throw DevelopmentError("Packaged binary does not identify the clean source candidate")
        }
        let product = distribution.appendingPathComponent(name)
        let binary = product.appendingPathComponent("pellar")
        let skill = try DistributionBuilder.offline(binary: binary, arguments: ["skill"])
        try verifyPackagedSkill(skill["path"] as? String, in: product)
        try HomebrewFormula.write(distribution: product, output: output.appendingPathComponent("pellar.rb"))
        let credentials = OfflineVerifier.credentialPaths(home: FileManager.default.homeDirectoryForCurrentUser.path)
        let denied = credentials + [source.path]
        try OfflineVerifier.run(binary: binary, evidence: output.appendingPathComponent("offline"),
                                deniedPaths: denied, verifierExecutable: verifier)
        try verifyColdSchema(binary: binary, source: source, output: output, scratch: scratch, denied: denied)

        if let brew {
            let result = try DevelopmentIO.command("/usr/bin/python3", [
                source.appendingPathComponent("Tools/rehearse-homebrew.py").path,
                brew.path, verifier.path, product.path, output.path,
            ] + credentials, check: false)
            try DevelopmentIO.write(result.output + result.error, output.appendingPathComponent("homebrew.log"))
            try DevelopmentIO.require(result.status == 0, "Homebrew rehearsal failed. See homebrew.log.")
        }
        let report: [String: Any] = [
            "sourceCommit": commit, "publicSourceCommit": publicCommit,
            "archive": manifest["archive"] ?? NSNull(), "specificationLock": manifest["specificationLock"] ?? NSNull(),
            "signing": manifest["signing"] ?? NSNull(),
            "homebrew": brew == nil ? "formula_verified_install_not_run" : "installation_verified",
            "swiftTests": "passed", "published": false,
        ]
        let reportName = signingIdentity == nil ? Self.reportName : pendingSignedReportName
        try DevelopmentIO.write(DevelopmentIO.json(report), output.appendingPathComponent(reportName))
    }

    private static func verifyColdSchema(binary: URL, source: URL, output: URL, scratch: URL, denied: [String]) throws {
        try DevelopmentIO.temporary { home in
            let profile = home.appendingPathComponent("profile.sb")
            let rules = try denied.map { path in
                "(deny file-read* (subpath " + String(decoding: try JSONSerialization.data(withJSONObject: path, options: [.fragmentsAllowed, .withoutEscapingSlashes]), as: UTF8.self) + "))"
            }
            try DevelopmentIO.write(Data((["(version 1)", "(allow default)"] + rules).joined(separator: "\n").utf8), profile)
            let environment = ["HOME": home.path, "CFFIXED_USER_HOME": home.path, "PATH": "/usr/bin:/bin", "TMPDIR": home.path]
            let commands = [["api", "summary"], ["api", "show", "--method", "GET", "--path", "/v1/apps"]]
            var suite: [[String: Any]] = []
            for (index, arguments) in (commands + [commands[1]]).enumerated() {
                let result = try DevelopmentIO.command("/usr/bin/sandbox-exec",
                    ["-f", profile.path, binary.path] + arguments + ["--json", "--non-interactive"],
                    directory: home, environment: environment, check: false)
                let envelope = try DevelopmentIO.object(result.output)
                suite.append(["arguments": arguments, "exitCode": result.status, "envelope": envelope])
                try DevelopmentIO.write(DevelopmentIO.json(suite), output.appendingPathComponent("schema-download.json"))
                let data = envelope["data"] as? [String: Any]
                try DevelopmentIO.require(result.status == 0 && envelope["ok"] as? Bool == true &&
                    data?["credentialAccess"] as? Bool == false && data?["networkRequests"] as? Bool == (index == 1),
                    "Expected offline summary, first schema download, and cached lookup. See schema-download.json.")
            }
            let lock = try DevelopmentIO.object(DevelopmentIO.read(source.appendingPathComponent("Vendor/apple-openapi-lock.json")))
            guard let sha = lock["specSHA256"] as? String else { throw DevelopmentError("Missing schema checksum") }
            let cached = try pinnedSpecification(sha256: sha, home: home, environment: ProcessInfo.processInfo.environment)
            try CatalogGenerator(root: source).run(check: true, specPath: cached)
            let buildVariables = ["HOME", "TMPDIR", "DEVELOPER_DIR", "SDKROOT", "CLANG_MODULE_CACHE_PATH", "SWIFTPM_MODULECACHE_OVERRIDE"]
            var testEnvironment = ProcessInfo.processInfo.environment.filter { buildVariables.contains($0.key) }
            testEnvironment["PATH"] = "/usr/bin:/bin"
            testEnvironment["PELLAR_OPENAPI_SPEC_PATH"] = cached.path
            let tests = try DevelopmentIO.command("/usr/bin/swift", [
                "test", "--package-path", source.path, "--scratch-path", scratch.path, "--disable-automatic-resolution",
            ], environment: testEnvironment, check: false)
            try DevelopmentIO.write(tests.output + tests.error, output.appendingPathComponent("swift-test.log"))
            try DevelopmentIO.require(tests.status == 0, "Offline Swift tests failed. See swift-test.log.")

        }
    }

    /// The pinned Apple OpenAPI bytes the catalog check and offline tests need. Once Apple replaces its published
    /// file, the download cannot supply them, so the maintainer passes the pinned JSON through PELLAR_OPENAPI_SPEC_PATH.
    static func pinnedSpecification(sha256: String, home: URL, environment: [String: String]) throws -> URL {
        let cached = home.appendingPathComponent("Library/Caches/Pellar/OfficialAPI/\(sha256).json")
        if FileManager.default.fileExists(atPath: cached.path) { return cached }
        guard let path = environment["PELLAR_OPENAPI_SPEC_PATH"], path.hasPrefix("/") else {
            throw DevelopmentError("Apple's current OpenAPI download is not the pinned specification (SHA-256 \(sha256)). Set PELLAR_OPENAPI_SPEC_PATH to the pinned JSON and rehearse again.")
        }
        let supplied = URL(fileURLWithPath: path)
        try DevelopmentIO.require(DevelopmentIO.hash(try DevelopmentIO.read(supplied)) == sha256,
            "PELLAR_OPENAPI_SPEC_PATH is not the pinned OpenAPI JSON (SHA-256 \(sha256)).")
        return supplied
    }
}
