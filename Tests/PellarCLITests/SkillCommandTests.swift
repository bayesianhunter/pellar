import Foundation
import Testing

@testable import PellarCLI

struct SkillCommandTests {
    @Test("skill is located from the resolved installation, including Homebrew symlinks", arguments: ["archive", "homebrew", "source"])
    func installedLayouts(_ layout: String) throws {
        let fixture = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: fixture) }
        let binary: URL
        let skillRoot: URL
        switch layout {
        case "homebrew":
            let cellar = fixture.appendingPathComponent("Cellar/pellar/0.66.0")
            binary = cellar.appendingPathComponent("bin/pellar")
            skillRoot = cellar.appendingPathComponent("share/pellar")
        case "source":
            binary = fixture.appendingPathComponent(".build/out/Products/Debug/pellar")
            skillRoot = fixture
        default:
            binary = fixture.appendingPathComponent("pellar")
            skillRoot = fixture
        }
        try FileManager.default.createDirectory(at: binary.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: binary)
        if layout == "source" { try Data().write(to: fixture.appendingPathComponent("Package.swift")) }
        let executable: URL
        if layout == "homebrew" {
            executable = fixture.appendingPathComponent("bin/pellar")
            try FileManager.default.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(at: executable, withDestinationURL: binary)
        } else {
            executable = binary
        }

        #expect(SkillCommand.locate(beside: executable) == nil)
        let skill = skillRoot.appendingPathComponent("Skills/pellar/SKILL.md")
        try FileManager.default.createDirectory(at: skill.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("fixture".utf8).write(to: skill)
        #expect(SkillCommand.locate(beside: executable)?.path == skill.resolvingSymlinksInPath().path)
    }
}
