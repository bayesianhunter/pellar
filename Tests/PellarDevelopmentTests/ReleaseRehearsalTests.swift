import Foundation
import Testing

@testable import PellarDevelopment

struct ReleaseRehearsalTests {
    @Test("packaged skill verification accepts aliases of the distribution path")
    func packagedSkillPathAlias() throws {
        try DevelopmentIO.temporary { fixture in
            let product = fixture.appendingPathComponent("distribution")
            let skill = "Skills/pellar/SKILL.md"
            try DevelopmentIO.write(Data("packaged skill\n".utf8), product.appendingPathComponent(skill))
            let alias = fixture.appendingPathComponent("alias")
            try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: product)

            try ReleaseRehearsal.verifyPackagedSkill(alias.appendingPathComponent(skill).path, in: product)
            #expect(throws: DevelopmentError.self) {
                try ReleaseRehearsal.verifyPackagedSkill(fixture.appendingPathComponent(skill).path, in: product)
            }
        }
    }

    @Test("source projection uses the committed allowlist and starts a new root")
    func frozenSource() throws {
        try DevelopmentIO.temporary { fixture in
            let checkout = fixture.appendingPathComponent("source")
            let output = fixture.appendingPathComponent("result")
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
            let readme = checkout.appendingPathComponent("README.md")
            try DevelopmentIO.write(Data("frozen\n".utf8), readme)
            let allowlist = checkout.appendingPathComponent("Private/tools/public-files")
            try DevelopmentIO.write(Data("# Public files\nREADME.md\nSources/*.swift\n.github/workflows/ci.yml\n".utf8), allowlist)
            try DevelopmentIO.write(Data(#"{"app":"com.example.private"}"#.utf8),
                                    checkout.appendingPathComponent("Private/record.json"))
            try DevelopmentIO.write(Data("private fixture".utf8), checkout.appendingPathComponent("Sources/local/Private.swift"))
            try DevelopmentIO.write(Data("private workflow".utf8), checkout.appendingPathComponent(".github/workflows/apple-upstream.yml"))
            try DevelopmentIO.write(Data("review fixture".utf8), checkout.appendingPathComponent("Vendor/apple-upstream-review.json"))
            let publicFile = "Sources/PellarCore/示例.swift"
            try DevelopmentIO.write(Data("public fixture".utf8), checkout.appendingPathComponent(publicFile))
            let ci = Data("public workflow".utf8)
            try DevelopmentIO.write(ci, checkout.appendingPathComponent(".github/workflows/ci.yml"))
            _ = try DevelopmentIO.command("/usr/bin/git", ["init", "--quiet", "--template="], directory: checkout)
            _ = try DevelopmentIO.command("/usr/bin/git", ["add", "."], directory: checkout)
            _ = try DevelopmentIO.command("/usr/bin/git", ["-c", "core.hooksPath=/dev/null", "-c", "commit.gpgsign=false",
                "-c", "user.name=Pellar", "-c", "user.email=fixture@example.invalid", "commit", "-qm", "test source"], directory: checkout)
            let original = try DevelopmentIO.command("/usr/bin/git", ["rev-parse", "HEAD"], directory: checkout)
            let commit = String(decoding: original.output, as: UTF8.self).trimmingCharacters(in: .newlines)
            try DevelopmentIO.write(Data("uncommitted\n".utf8), readme)
            try DevelopmentIO.write(Data("Vendor/*.json\n".utf8), allowlist)

            let author = try ReleaseRehearsal.SourceAuthor(name: "Public Maintainer", email: "release@example.invalid")
            let result = try ReleaseRehearsal.prepareSource(root: checkout, commit: commit, output: output, author: author)
            #expect(try DevelopmentIO.read(result.source.appendingPathComponent("README.md")) == Data("frozen\n".utf8))
            #expect(!FileManager.default.fileExists(atPath: result.source.appendingPathComponent("Private").path))
            #expect(!FileManager.default.fileExists(atPath: result.source.appendingPathComponent("Sources/local").path))
            #expect(!FileManager.default.fileExists(atPath: result.source.appendingPathComponent(".github/workflows/apple-upstream.yml").path))
            #expect(!FileManager.default.fileExists(atPath: result.source.appendingPathComponent("Vendor").path))
            #expect(try DevelopmentIO.read(result.source.appendingPathComponent(publicFile)) == Data("public fixture".utf8))
            #expect(try DevelopmentIO.read(result.source.appendingPathComponent(".github/workflows/ci.yml")) == ci)
            #expect(result.publicCommit != commit)
            let history = try DevelopmentIO.command("/usr/bin/git", ["rev-list", "--all", "--count"], directory: result.source)
            #expect(String(decoding: history.output, as: UTF8.self) == "1\n")
            let metadata = try DevelopmentIO.command("/usr/bin/git", [
                "show", "-s", "--format=%an%n%ae%n%cn%n%ce", result.publicCommit,
            ], directory: result.source)
            let fields = String(decoding: metadata.output, as: UTF8.self).split(separator: "\n")
            #expect(fields == ["Public Maintainer", "release@example.invalid", "Public Maintainer", "release@example.invalid"])
            let raw = try DevelopmentIO.command("/usr/bin/git", ["cat-file", "commit", result.publicCommit], directory: result.source)
            let timestampHeaders = String(decoding: raw.output, as: UTF8.self).split(separator: "\n")
                .filter { $0.hasPrefix("author ") || $0.hasPrefix("committer ") }
            #expect(timestampHeaders.count == 2 && timestampHeaders.allSatisfy { $0.hasSuffix(" +0000") })
            #expect(FileManager.default.fileExists(atPath: output.appendingPathComponent("public-source.bundle").path))

            let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
                .deletingLastPathComponent().deletingLastPathComponent()
            let shellPath = "Private/tools/public-boundary.sh"
            let shell = repository.appendingPathComponent(shellPath)
            if FileManager.default.fileExists(atPath: shell.path) {
                let copiedShell = checkout.appendingPathComponent(shellPath)
                try FileManager.default.copyItem(at: shell, to: copiedShell)
                let checked = fixture.appendingPathComponent("checked")
                _ = try DevelopmentIO.command("/bin/zsh", [copiedShell.path, checked.path, commit])
                _ = try DevelopmentIO.command("/usr/bin/diff", ["-qr", "-x", ".git", checked.path, result.source.path])
            }
        }
    }

    @Test("counting exported files never enters the repository metadata Git may be rewriting")
    func exportCountSkipsGitMetadata() throws {
        try DevelopmentIO.temporary { fixture in
            try DevelopmentIO.write(Data("public\n".utf8), fixture.appendingPathComponent("README.md"))
            let objects = fixture.appendingPathComponent(".git/objects/ab")
            try FileManager.default.createDirectory(at: objects, withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(atPath: objects.appendingPathComponent("moved").path,
                                                       withDestinationPath: fixture.appendingPathComponent("missing").path)

            #expect(throws: DevelopmentError.self) { try DevelopmentIO.files(fixture) }
            let files = try DevelopmentIO.files(fixture, skippingDirectory: ".git")
            #expect(try files.map { try DevelopmentIO.relativePath($0, inside: fixture) } == ["README.md"])
        }
    }

    @Test("public source author identity rejects invalid Git headers", arguments: [
        ("", "release@example.invalid"), ("Maintainer\nOther", "release@example.invalid"),
        ("Maintainer", "release@example.invalid\n"), ("Maintainer", "Display <release@example.invalid>"),
    ])
    func invalidAuthor(name: String, email: String) {
        #expect(throws: DevelopmentError.self) { try ReleaseRehearsal.SourceAuthor(name: name, email: email) }
    }

    @Test("the pinned specification comes from the cache, else only from a supplied file with the pinned digest")
    func pinnedSpecificationSource() throws {
        try DevelopmentIO.temporary { fixture in
            let pinned = Data("pinned specification\n".utf8), sha = DevelopmentIO.hash(pinned)
            let home = fixture.appendingPathComponent("home"), supplied = fixture.appendingPathComponent("pinned.json")
            let wrong = fixture.appendingPathComponent("newer.json")
            try DevelopmentIO.write(pinned, supplied)
            try DevelopmentIO.write(Data("newer specification\n".utf8), wrong)
            try DevelopmentIO.write(Data("newer specification\n".utf8), home.appendingPathComponent("Library/Caches/Pellar/OfficialAPI/other.json"))

            #expect(throws: DevelopmentError.self) { try ReleaseRehearsal.pinnedSpecification(sha256: sha, home: home, environment: [:]) }
            #expect(throws: DevelopmentError.self) {
                try ReleaseRehearsal.pinnedSpecification(sha256: sha, home: home, environment: ["PELLAR_OPENAPI_SPEC_PATH": wrong.path])
            }
            #expect(try ReleaseRehearsal.pinnedSpecification(sha256: sha, home: home, environment: ["PELLAR_OPENAPI_SPEC_PATH": supplied.path]) == supplied)
            let cached = home.appendingPathComponent("Library/Caches/Pellar/OfficialAPI/\(sha).json")
            try DevelopmentIO.write(pinned, cached)
            #expect(try ReleaseRehearsal.pinnedSpecification(sha256: sha, home: home, environment: [:]) == cached)
        }
    }
}
