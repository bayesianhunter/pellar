import PellarCore
import Foundation
import Testing

@Suite("Dependency inventory")
struct DependencyInventoryTests {
    static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()

    /// Covers the conventions used by current source call sites. Keep computed
    /// integrations in review; this deliberately does not claim to parse Swift.
    static func dependencies(in source: String) throws -> Set<String> {
        let patterns = [
            #"\.(?:absolutePath|allowedPathName)\(\s*"([^"]+)""#,
            #"\b(?:environment|parent|effectiveEnvironment)\["([A-Z][A-Z0-9_]+)"\]"#,
            #"\b\w*[Ee]nvironmentKey\s*=\s*"([A-Z][A-Z0-9_]+)""#,
            #"\b(?:defaultRelativePath|discoveryDirectory)\s*=\s*"([^"]+)""#,
            #"\b((?:PELLAR_|ASC_|SENTRY_)[A-Z0-9_]+)\b"#,
        ]
        var result: Set<String> = []
        for pattern in patterns {
            let regex = try NSRegularExpression(pattern: pattern)
            for match in regex.matches(in: source, range: NSRange(source.startIndex..., in: source)) {
                if let range = Range(match.range(at: 1), in: source) { result.insert(String(source[range])) }
            }
        }
        return result
    }

    @Test("new tools, environment inputs and configuration paths require inventory entries")
    func sourceInputsAreDocumented() throws {
        let inventory = try String(contentsOf: Self.root.appendingPathComponent("docs").appendingPathComponent("dependencies.md"), encoding: .utf8)
        let sources = Self.root.appendingPathComponent("Sources")
        let walker = try #require(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        var required = CommandSpec.allowedPathNames.union(CommandSpec.allowedEnvironmentKeys)
        for case let file as URL in walker where file.pathExtension == "swift" {
            required.formUnion(try Self.dependencies(in: String(contentsOf: file, encoding: .utf8)))
        }
        for name in ["pellar"] {
            required.formUnion(try Self.dependencies(in: String(contentsOf: Self.root.appendingPathComponent("bin/\(name)"), encoding: .utf8)))
        }
        for token in required.sorted() {
            #expect(inventory.contains("`\(token)`"), "Undocumented external input: \(token)")
        }
    }

    @Test("extractor detects new literal dependencies without treating ordinary paths as configuration")
    func extractorBoundaries() throws {
        let sample = #"""
        executable: .absolutePath("/usr/bin/new-tool")
        executable: .allowedPathName("new-tool")
        environment["NEW_SERVICE_TOKEN"]
        static let customEnvironmentKey = "CUSTOM_CONFIG"
        static let defaultRelativePath = ".config/new-service/config.json"
        let artifact = "/tmp/user-artifact.ipa"
        """#
        #expect(try Self.dependencies(in: sample) == ["/usr/bin/new-tool", "new-tool", "NEW_SERVICE_TOKEN",
                                                     "CUSTOM_CONFIG", ".config/new-service/config.json"])
    }

    @Test("all resolved third-party pins are attributed with their exact version")
    func resolvedPackagesAreDocumented() throws {
        let inventory = try String(contentsOf: Self.root.appendingPathComponent("docs").appendingPathComponent("dependencies.md"), encoding: .utf8)
        let data = try Data(contentsOf: Self.root.appendingPathComponent("Package.resolved"))
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let pins = try #require(object["pins"] as? [[String: Any]])
        #expect(!pins.isEmpty)
        for pin in pins {
            let identity = try #require(pin["identity"] as? String)
            let url = try #require(pin["location"] as? String)
            let state = try #require(pin["state"] as? [String: Any])
            let version = try #require(state["version"] as? String)
            let row = try #require(inventory.split(separator: "\n").first { $0.hasPrefix("| \(identity) |") })
            #expect(row.contains("| \(url) | \(version) |"))
        }
    }
}
