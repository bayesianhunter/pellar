import ArgumentParser
import Foundation
import Testing

@testable import PellarCLI

/// The skill names commands, flags and guide topics; renaming any of them must
/// fail here rather than leave an agent following instructions that no longer run.
@Suite("packaged skill stays true to the command surface")
struct SkillReferenceTests {
    private static let skill = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Skills/pellar")

    private static func documents() throws -> [(name: String, text: String)] {
        let references = skill.appendingPathComponent("references")
        let names = try FileManager.default.contentsOfDirectory(atPath: references.path)
            .filter { $0.hasSuffix(".md") }.sorted()
        return try [("SKILL.md", String(contentsOf: skill.appendingPathComponent("SKILL.md"), encoding: .utf8))]
            + names.map { ("references/\($0)", try String(contentsOf: references.appendingPathComponent($0), encoding: .utf8)) }
    }

    private static func matches(_ pattern: String, in text: String, group: Int = 1) throws -> [String] {
        let regex = try NSRegularExpression(pattern: pattern, options: [.anchorsMatchLines])
        return regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap {
            Range($0.range(at: group), in: text).map { String(text[$0]) }
        }
    }

    /// Every `pellar …` invocation in inline code or a fenced block, with
    /// backslash continuations joined.
    private static func invocations(in text: String) throws -> [String] {
        let fenced = try matches("^```[a-z]*\\n([\\s\\S]*?)^```", in: text)
            .map { $0.replacingOccurrences(of: "\\\n", with: " ") }
            .flatMap { $0.split(separator: "\n").map(String.init) }
        let inline = try matches("`([^`\\n]*(?:\\n[^`\\n]*)*)`", in: text)
            .map { $0.replacingOccurrences(of: "\n", with: " ") }
        return (fenced + inline).compactMap { candidate in
            let trimmed = candidate.trimmingCharacters(in: .whitespaces)
            for prefix in ["pellar ", "bin/pellar ", "./bin/pellar "] where trimmed.hasPrefix(prefix) {
                return String(trimmed.dropFirst(prefix.count))
            }
            return nil
        }
    }

    @Test("every pellar command and flag the skill shows exists")
    func commandsAndFlagsResolve() throws {
        let catalog = try CommandCatalog.load(root: PellarCommand.self)
        var checked = 0
        for document in try Self.documents() {
            for invocation in try Self.invocations(in: document.text) {
                let tokens = invocation.split(whereSeparator: \.isWhitespace).map(String.init)
                var path: [String] = []
                for token in tokens {
                    guard token.range(of: "^[a-z][a-z0-9-]*$", options: .regularExpression) != nil else { break }
                    path.append(token)
                }
                guard !path.isEmpty else { continue }
                var command: CommandCatalog.Command?
                #expect(throws: Never.self, "\(document.name): `pellar \(invocation)`") {
                    command = try CommandCatalog.resolve(path, in: catalog)
                }
                guard let command else { continue }
                let flags = Set((command.arguments ?? []).flatMap { ($0.names ?? []).map(\.flag) })
                for token in tokens where token.hasPrefix("--") {
                    let flag = String(token.prefix { $0 != "=" })
                    #expect(flags.contains(flag), "\(document.name): `pellar \(path.joined(separator: " "))` has no \(flag)")
                }
                checked += 1
            }
        }
        #expect(checked > 0)
    }

    @Test("every guide topic the skill routes to exists")
    func topicsResolve() throws {
        let known = Set(GuideTopic.allCases.map(\.rawValue))
        for document in try Self.documents() {
            for topic in try Self.matches("guide --topic ([a-z-]+)", in: document.text) {
                #expect(known.contains(topic), "\(document.name): unknown guide topic \(topic)")
            }
        }
        let skill = try Self.documents()[0].text
        let routing = try #require(skill.components(separatedBy: "## Route the request").dropFirst().first?
            .components(separatedBy: "\n## ").first)
        var routed = 0
        for row in routing.split(separator: "\n") where row.hasPrefix("| ") && !row.contains("Guide topic") {
            let cells = row.split(separator: "|", omittingEmptySubsequences: false)
            guard cells.count > 2 else { continue }
            for topic in try Self.matches("`([a-z-]+)`", in: String(cells[2])) {
                #expect(known.contains(topic), "routing table names unknown guide topic \(topic)")
                routed += 1
            }
        }
        #expect(routed > 0)
    }

    @Test("every relative link in the skill resolves")
    func linksResolve() throws {
        for document in try Self.documents() {
            let base = Self.skill.appendingPathComponent(document.name).deletingLastPathComponent()
            for target in try Self.matches("\\]\\(([^)#:]+)(?:#[^)]*)?\\)", in: document.text) {
                let resolved = base.appendingPathComponent(target).standardizedFileURL.path
                #expect(FileManager.default.fileExists(atPath: resolved), "\(document.name): broken link \(target)")
            }
        }
    }

    @Test("Keychain setup examples never pass a password value in process arguments")
    func keychainSetupKeepsPasswordsOutOfArguments() throws {
        for document in try Self.documents() {
            let scripts = try Self.matches("^```(?:sh|bash|zsh)\\n([\\s\\S]*?)^```", in: document.text)
            for script in scripts {
                let commands = script.replacingOccurrences(of: "\\\n", with: " ")
                let unsafe = try Self.matches(
                    #"((?:/usr/bin/)?security[ \t]+add-(?:generic|internet)-password\b[^\n]*[ \t]-w[ \t]+[^;\s])"#,
                    in: commands)
                #expect(unsafe.isEmpty, "\(document.name): Keychain password passed through argv")
            }
        }
    }

    @Test("SKILL.md stays small enough to load on every activation")
    func skillSize() throws {
        let lines = try Self.documents()[0].text.split(separator: "\n", omittingEmptySubsequences: false).count
        #expect(lines <= 200, "SKILL.md has \(lines) lines; move detail into references/")
    }
}
