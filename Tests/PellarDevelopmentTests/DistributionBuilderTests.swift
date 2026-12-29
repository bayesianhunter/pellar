import Foundation
import Testing
@testable import PellarDevelopment

@Suite struct DistributionBuilderTests {
    private func fixture(_ body: (URL, URL, DistributionBuilder) throws -> Void) throws {
        try DevelopmentIO.temporary { temporary in
            let root = temporary.appendingPathComponent("source")
            for name in ["LICENSE", "NOTICE", "THIRD_PARTY_NOTICES.md", "README.md", "README.zh-Hans.md", "INSTALL.md", "SECURITY.md", "CONTRIBUTING.md", "AGENTS.md", "CHANGELOG.md", "docs/contract.md", "Examples/README.md", "THIRD_PARTY_LICENSES/Swift-Runtime-Library-Exception.txt", "THIRD_PARTY_LICENSES/swift-argument-parser.txt", "THIRD_PARTY_LICENSES/swift-subprocess.txt", "THIRD_PARTY_LICENSES/swift-system.txt", "Skills/pellar/SKILL.md"] {
                try DevelopmentIO.write(Data("synthetic \(name)".utf8), root.appendingPathComponent(name))
            }
            let lock: [String: Any] = ["schemaVersion": "pellar/1.0.0", "specVersion": "4.5.1", "specSHA256": String(repeating: "a", count: 64), "sourceURL": DevelopmentIO.specificationURL]
            try DevelopmentIO.write(DevelopmentIO.json(lock), root.appendingPathComponent("Vendor/apple-openapi-lock.json"))
            let binary = temporary.appendingPathComponent("binary")
            try DevelopmentIO.write(Data("synthetic executable bytes".utf8), binary)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
            try body(temporary, binary, DistributionBuilder(root: root))
        }
    }
    @Test("only Developer ID packages require a dated first changelog entry matching the binary")
    func releaseDates() throws {
        try fixture { _, _, builder in
            let file = builder.root.appendingPathComponent("CHANGELOG.md")
            let dated = "## 1.2.3 (2024-02-29)"
            try DevelopmentIO.write(Data("# Changelog\n\n\(dated)".utf8), file)
            try builder.checkReleaseDate(version: "1.2.3", developerID: true)
            for text in ["# Changelog", "## 1.2.3 (unreleased)", "## 1.2.3 (2025-02-29)", "## 1.2.4 (2025-02-28)\n\(dated)"] {
                try DevelopmentIO.write(Data(text.utf8), file)
                try builder.checkReleaseDate(version: "1.2.3", developerID: false)
                #expect(throws: DevelopmentError.self) {
                    try builder.checkReleaseDate(version: "1.2.3", developerID: true)
                }
            }
        }
    }

    @Test("documented standalone download, install and uninstall work in the user's shell",
          arguments: ["clean", "replacement", "failed-launch", "failed-skill"], ["sh", "zsh"])
    func documentedUninstall(scenario: String, shell: String) throws {
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let instructions = try String(contentsOf: source.appendingPathComponent("INSTALL.md"), encoding: .utf8)
        func block(after marker: String) throws -> String {
            let section = try #require(instructions.components(separatedBy: marker).last)
            return try #require(section.components(separatedBy: "```sh\n").dropFirst().first?.components(separatedBy: "```").first)
        }
        let downloadBlock = try block(after: "## Use a distribution")
        let installBlock = try block(after: "Then verify the archive, install it")
        let firstLaunchBlock = try block(after: "### First launch before automation")
        let uninstallBlock = try block(after: "For a standalone installation,")
        try DevelopmentIO.temporary { root in
            let fm = FileManager.default
            let name = "pellar-12.3.4-darwin-arm64"
            let package = root.appendingPathComponent(name)
            let share = root.appendingPathComponent(".local/share/pellar")
            let install = share.appendingPathComponent(name)
            let bin = root.appendingPathComponent(".local/bin")
            let launcher = bin.appendingPathComponent("pellar")
            let program = package.appendingPathComponent("pellar")
            try DevelopmentIO.write(Data(#"""
                #!/bin/sh
                case "$1" in
                  uninstall) [ "$2" = --purge ] ;;
                  version) [ "$LAUNCH_TEST" != failed-launch ] || exit 137 ;;
                  skill) [ "$LAUNCH_TEST" != failed-skill ] || exit 143 ;;
                  *) exit 1 ;;
                esac
                """#.utf8), program)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: program.path)
            let archive = name + ".tar.gz"
            _ = try DevelopmentIO.command("/usr/bin/tar", ["-czf", archive, name], directory: root)
            let sum = try DevelopmentIO.command("/usr/bin/shasum", ["-a", "256", archive], directory: root)
            try DevelopmentIO.write(sum.output, root.appendingPathComponent("SHA256SUMS"))
            let environment = [
                "HOME": root.path, "ZDOTDIR": root.path, "PATH": bin.path + ":/usr/bin:/bin", "package": name,
                "install": install.path, "launcher": launcher.path, "LAUNCH_TEST": scenario,
            ]
            func pasted(_ block: String) throws -> DevelopmentIO.CommandResult {
                if shell == "sh" {
                    return try DevelopmentIO.command("/bin/sh", ["-c", block], directory: root,
                                                     environment: environment, check: false)
                }
                let input = root.appendingPathComponent("pasted-command")
                try DevelopmentIO.write(Data((block + "\nexit $?\n").utf8), input)
                return try DevelopmentIO.command("/bin/sh", ["-c", "exec /bin/zsh -fi < \"$1\"", "sh", input.path],
                                                 directory: root, environment: environment, check: false)
            }
            let stubs = #"""
                unset package
                uname() { echo arm64; }
                curl() {
                  echo "$2" >> requests
                  if [ "$2" = https://api.github.com/repos/bayesianhunter/pellar/releases/latest ]; then
                    echo '{"tag_name":"v12.3.4"}'
                  fi
                }
                """#
            let installation = try pasted(stubs + "\n" + downloadBlock + "\n" + installBlock)
            let base = "https://github.com/bayesianhunter/pellar/releases/download/v12.3.4"
            let requests = try String(contentsOf: root.appendingPathComponent("requests"), encoding: .utf8)
            #expect(requests.split(separator: "\n").map(String.init) == [
                "https://api.github.com/repos/bayesianhunter/pellar/releases/latest",
                "\(base)/\(archive)", "\(base)/SHA256SUMS",
            ])
            let firstLaunch = try pasted("cd \"$install\" &&\n" + firstLaunchBlock)
            if scenario == "failed-launch" || scenario == "failed-skill" {
                #expect(installation.status == (scenario == "failed-launch" ? 137 : 143))
                #expect(firstLaunch.status == installation.status)
                #expect(try fm.contentsOfDirectory(atPath: bin.path).isEmpty)
                return
            }
            #expect(firstLaunch.status == 0)
            try #require(installation.status == 0, "\(String(decoding: installation.error, as: UTF8.self))")
            #expect(try fm.destinationOfSymbolicLink(atPath: launcher.path) == install.appendingPathComponent("pellar").path)
            if scenario == "replacement" {
                let hook = bin.appendingPathComponent("diff")
                try DevelopmentIO.write(Data(#"""
                    #!/bin/sh
                    /usr/bin/diff "$@" || exit 1
                    case "$3" in */.pellar-uninstall-*/package)
                      mkdir "$install" && echo user > "$install/pellar" && echo user > "$launcher" || exit 1 ;;
                    esac
                    """#.utf8), hook)
                try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hook.path)
            }
            let removal = try pasted(uninstallBlock)
            try #require(removal.status == 0, "\(String(decoding: removal.error, as: UTF8.self))")
            if scenario == "replacement" {
                #expect(try String(contentsOf: install.appendingPathComponent("pellar"), encoding: .utf8) == "user\n")
                #expect(try String(contentsOf: launcher, encoding: .utf8) == "user\n")
            } else {
                #expect(!fm.fileExists(atPath: share.path))
                #expect(try fm.contentsOfDirectory(atPath: bin.path).isEmpty)
            }
        }
    }

    @Test("a distribution includes one executable and notices without an installer or resource sidecar")
    func portableLayout() throws {
        try fixture { temporary, binary, builder in
            let output = temporary.appendingPathComponent("release"), name = "pellar-0.44.0-darwin-arm64"
            try builder.assemble(binary: binary, output: output, name: name, official: [:])
            let product = output.appendingPathComponent(name)
            try DistributionBuilder.verify(distribution: product)
            let files = try DevelopmentIO.files(product).map { try DevelopmentIO.relativePath($0, inside: product) }
            for name in ["pellar", "README.md", "README.zh-Hans.md", "LICENSE", "NOTICE", "THIRD_PARTY_NOTICES.md", "THIRD_PARTY_LICENSES/Swift-Runtime-Library-Exception.txt"] { #expect(files.contains(name)) }
            #expect(!files.contains("AGENTS.md"))
            #expect(!files.contains("CONTRIBUTING.md"))
            #expect(!files.contains { $0.hasSuffix(".py") || $0.contains(".bundle/") || $0.contains("receipt") || $0.hasPrefix(".pellar/") })
            let permissions = try FileManager.default.attributesOfItem(atPath: product.appendingPathComponent("pellar").path)[.posixPermissions] as? Int
            #expect(permissions == 0o755)
            let archive = output.appendingPathComponent(name + ".tar.gz")
            let contents = try DevelopmentIO.command("/usr/bin/tar", ["-tzf", archive.path])
            #expect(String(decoding: contents.output, as: UTF8.self).contains(name + "/pellar"))
            for (options, owner) in [
                (["-tvzf", archive.path], ["root", "root"]),
                (["--numeric-owner", "-tvzf", archive.path], ["0", "0"]),
            ] {
                let listing = try DevelopmentIO.command("/usr/bin/tar", options)
                let rows = String(decoding: listing.output, as: UTF8.self).split(separator: "\n")
                #expect(!rows.isEmpty)
                for row in rows {
                    #expect(row.split(whereSeparator: \.isWhitespace).dropFirst(2).prefix(2).map(String.init) == owner)
                }
            }
            let hash = try DevelopmentIO.hash(DevelopmentIO.read(archive))
            #expect(try String(contentsOf: output.appendingPathComponent("SHA256SUMS"), encoding: .utf8) == "\(hash)  \(name).tar.gz\n")
            let manifest = try DevelopmentIO.object(DevelopmentIO.read(output.appendingPathComponent("manifest.json")))
            #expect(manifest["specMode"] as? String == "on_demand")
            #expect(manifest["publicationCleared"] as? Bool == false)
        }
    }
    @Test("distribution verification rejects damaged or injected files", arguments: ["extra", "missing", "changed", "symlink", "manifest-path"])
    func tamperingFails(_ scenario: String) throws {
        try fixture { temporary, binary, builder in
            let output = temporary.appendingPathComponent("release"), name = "pellar-0.44.0-darwin-arm64"
            try builder.assemble(binary: binary, output: output, name: name, official: [:])
            let product = output.appendingPathComponent(name), executable = product.appendingPathComponent("pellar")
            switch scenario {
            case "extra": try Data([1]).write(to: product.appendingPathComponent("unlisted"))
            case "missing": try FileManager.default.removeItem(at: executable)
            case "changed": try Data([1]).write(to: executable)
            case "symlink":
                try FileManager.default.removeItem(at: executable)
                try FileManager.default.createSymbolicLink(at: executable, withDestinationURL: binary)
            default:
                let path = output.appendingPathComponent("manifest.json")
                var manifest = try DevelopmentIO.object(DevelopmentIO.read(path)), files = manifest["files"] as! [String: [String: Any]]
                files["../escape"] = ["bytes": 0, "sha256": String(repeating: "a", count: 64)]
                manifest["files"] = files; try DevelopmentIO.write(DevelopmentIO.json(manifest), path)
            }
            #expect(throws: DevelopmentError.self) { try DistributionBuilder.verify(distribution: product) }
        }
    }
    @Test("packaging never replaces an existing output or writes inside source")
    func outputBoundaries() throws {
        try fixture { temporary, binary, builder in
            let output = temporary.appendingPathComponent("existing")
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
            let sentinel = output.appendingPathComponent("sentinel"); try Data([42]).write(to: sentinel)
            #expect(throws: DevelopmentError.self) { try builder.assemble(binary: binary, output: output, name: "pellar-1.0-darwin-arm64", official: [:]) }
            #expect(try Data(contentsOf: sentinel) == Data([42]))
            let alias = temporary.appendingPathComponent("source-alias")
            try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: builder.root)
            for inside in [builder.root.appendingPathComponent("release"), alias.appendingPathComponent("release")] {
                #expect(throws: DevelopmentError.self) { try builder.assemble(binary: binary, output: inside, name: "pellar-1.0-darwin-arm64", official: [:]) }
                #expect(!FileManager.default.fileExists(atPath: inside.path))
            }
        }
    }
    @Test("unsafe distribution inputs fail without publishing a partial output", arguments: ["symlink", "private-key"])
    func unsafeSourceFails(_ scenario: String) throws {
        try fixture { temporary, binary, builder in
            if scenario == "symlink" {
                let notice = builder.root.appendingPathComponent("NOTICE")
                try FileManager.default.removeItem(at: notice)
                try FileManager.default.createSymbolicLink(at: notice, withDestinationURL: binary)
            } else {
                try DevelopmentIO.write(Data("synthetic, not a key".utf8), builder.root.appendingPathComponent("Skills/pellar/unsafe.p8"))
            }
            let output = temporary.appendingPathComponent("release")
            #expect(throws: DevelopmentError.self) { try builder.assemble(binary: binary, output: output, name: "pellar-1.0-darwin-arm64", official: [:]) }
            #expect(!FileManager.default.fileExists(atPath: output.path))
        }
    }

    @Test("Homebrew uses the verified archive hash, platform and version", arguments: ["arm64", "x86_64"])
    func formulaIdentity(_ architecture: String) throws {
        try fixture { temporary, binary, builder in
            let output = temporary.appendingPathComponent("release"), name = "pellar-0.51.0-darwin-\(architecture)"
            try builder.assemble(binary: binary, output: output, name: name, official: [:])
            let formula = temporary.appendingPathComponent("pellar.rb")
            try HomebrewFormula.write(distribution: output.appendingPathComponent(name), output: formula)
            let text = try String(contentsOf: formula, encoding: .utf8)
            let hash = try DevelopmentIO.hash(DevelopmentIO.read(output.appendingPathComponent(name + ".tar.gz")))
            #expect(text.contains("releases/download/v0.51.0/\(name).tar.gz"))
            #expect(text.contains("sha256 \"\(hash)\""))
            #expect(text.contains("depends_on arch: :\(architecture)"))
            #expect(text.contains("bin.install \"pellar\""))
            #expect(text.contains("pkgshare.install \"README.md\", \"README.zh-Hans.md\""))
            #expect(text.contains("#{bin}/pellar init --no-probe"))
            #expect(throws: DevelopmentError.self) { try HomebrewFormula.write(distribution: output.appendingPathComponent(name), output: formula) }
        }
    }

    @Test("Homebrew refuses tampered archives and unsafe URLs", arguments: ["archive", "http", "credentials", "query", "interpolation"])
    func formulaRefusesUnsafeInput(_ scenario: String) throws {
        try fixture { temporary, binary, builder in
            let output = temporary.appendingPathComponent("release"), name = "pellar-0.51.0-darwin-arm64"
            try builder.assemble(binary: binary, output: output, name: name, official: [:])
            var base: String?
            switch scenario {
            case "archive": try Data("changed".utf8).write(to: output.appendingPathComponent(name + ".tar.gz"))
            case "http": base = "http://example.com/releases"
            case "credentials": base = "https://user:password@example.com/releases"
            case "query": base = "https://example.com/releases?token=synthetic"
            default: base = "https://example.com/\u{23}{system('unexpected')}"
            }
            let formula = temporary.appendingPathComponent("pellar.rb")
            #expect(throws: DevelopmentError.self) { try HomebrewFormula.write(distribution: output.appendingPathComponent(name), output: formula, archiveBaseURL: base) }
            #expect(!FileManager.default.fileExists(atPath: formula.path))
        }
    }

    @Test("offline setup smoke rejects legacy projections and false completion", arguments: ["valid", "legacy", "missing-setup", "complete", "wrong-action", "empty-questions", "probe", "scope"])
    func offlineSetupProjection(_ scenario: String) throws {
        var action: [String: Any] = ["kind": "answer", "questions": [["id": "key_path", "prompt": "Exact key path"]],
                                     "command": ["pellar", "init", "--no-probe", "--json", "--non-interactive"]]
        if scenario == "wrong-action" { action["kind"] = "run" }
        if scenario == "empty-questions" { action["questions"] = [[String: Any]]() }
        if scenario == "probe" { action["command"] = ["pellar", "init", "--json", "--non-interactive"] }
        var setup: [String: Any] = ["goal": "configure", "stage": "credentials", "status": "needs_answer", "nextAction": action,
                                    "notValidated": ["upload", "mutation_permissions"]]
        if scenario == "complete" { setup["status"] = "complete" }
        if scenario == "scope" { setup["notValidated"] = [String]() }
        var data: [String: Any] = ["setup": setup]
        if scenario == "legacy" { data["complete"] = false }
        if scenario == "missing-setup" { data.removeValue(forKey: "setup") }
        if scenario == "valid" {
            let result = try OfflineVerifier.setupProgress(data, stage: "credentials", status: "needs_answer", action: "answer")
            #expect(result["status"] as? String == "needs_answer")
        } else {
            #expect(throws: DevelopmentError.self) {
                try OfflineVerifier.setupProgress(data, stage: "credentials", status: "needs_answer", action: "answer")
            }
        }
    }
}
