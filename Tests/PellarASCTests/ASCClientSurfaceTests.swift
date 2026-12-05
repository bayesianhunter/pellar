import PellarCore
import Foundation
import Testing

/// Route existence does not establish request/response shapes, account permission or live behavior.
@Suite("App Store Connect API surface")
struct ASCClientSurfaceTests {
    /// `METHOD /path` with every path parameter collapsed to `{}`, so Swift
    /// interpolation and Apple's parameter names compare equal.
    private static func normalize(method: String, path: String) -> String {
        var collapsed = ""
        var index = path.startIndex
        while index < path.endIndex {
            let character = path[index]
            if character == "\\", path.index(after: index) < path.endIndex,
               path[path.index(after: index)] == "(" {
                collapsed += "{}"
                index = path.index(index, offsetBy: 2)
                var depth = 1
                while index < path.endIndex, depth > 0 {
                    if path[index] == "(" { depth += 1 }
                    if path[index] == ")" { depth -= 1 }
                    index = path.index(after: index)
                }
                continue
            }
            if character == "{" {
                collapsed += "{}"
                while index < path.endIndex, path[index] != "}" { index = path.index(after: index) }
                if index < path.endIndex { index = path.index(after: index) }
                continue
            }
            collapsed.append(character)
            index = path.index(after: index)
        }
        return "\(method) \(collapsed)"
    }

    /// The asset client chooses exactly two fixed resource names; expanding
    /// them checks both branches rather than treating the name as a path ID.
    private static func expandAssetRoute(_ route: String) -> [String] {
        let resources = ["appAssetLibraryImages", "appAssetLibraryVideos"]
        for method in ["GET", "POST", "PATCH", "DELETE"] {
            if route == "\(method) /v1/{}" {
                return resources.map { "\(method) /v1/\($0)" }
            }
            for suffix in ["/{}", "/{}/placements"] {
                if route == "\(method) /v1/{}\(suffix)" {
                    return resources.map { "\(method) /v1/\($0)\(suffix)" }
                }
            }
        }
        if route == "GET /v1/appAssetLibraries/{}/{}" {
            return ["images", "videos"].map { "GET /v1/appAssetLibraries/{}/\($0)" }
        }
        return [route]
    }

    private static func sourceFile(_ name: String) throws -> String {
        // Tests/PellarASCTests/<this file> → package root.
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(name), encoding: .utf8)
    }

    /// Apple's surface, normalized the same way.
    private static func publishedSurface() throws -> Set<String> {
        let index = try sourceFile("Vendor/asc-openapi-paths.txt")
        var surface: Set<String> = []
        for line in index.split(separator: "\n") {
            let parts = line.split(separator: " ", maxSplits: 1)
            guard parts.count == 2 else { continue }
            surface.insert(normalize(method: String(parts[0]), path: String(parts[1])))
        }
        return surface
    }

    /// Every versioned `path:` literal in the client, paired with the method of
    /// its call. Resources are versioned independently (`/v1`, `/v2`), so the
    /// written version is kept. `ASCRequest` and the fetch helpers default to
    /// `GET`, so an absent `method:` means `GET`.
    private static func calledSurface() throws -> [(file: String, call: String, line: Int)] {
        let catalog = try OfficialAPICatalog.bundled()
        let functionPattern = try NSRegularExpression(pattern: #"func\s+(\w+)\s*\("#)
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let sourceDirectory = root.appendingPathComponent("Sources/PellarASC")
        let files = try FileManager.default.contentsOfDirectory(at: sourceDirectory,
            includingPropertiesForKeys: nil).filter { $0.pathExtension == "swift" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        var called: [(String, String, Int)] = []
        for file in files {
            let source = try String(contentsOf: file, encoding: .utf8)
            let lines = source.split(separator: "\n", omittingEmptySubsequences: false)
            var function = ""
            for (offset, line) in lines.enumerated() {
                let text = String(line)
                if let match = functionPattern.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                   let range = Range(match.range(at: 1), in: text) { function = String(text[range]) }
                let prefixes = [#"path: ""#, #"let path = ""#]
                guard let pathRange = prefixes.compactMap({ text.range(of: $0) }).first else { continue }
                let afterQuote = text[pathRange.upperBound...]
                guard let closing = afterQuote.firstIndex(of: "\"") else { continue }
                let path = String(afterQuote[..<closing])
                guard path.hasPrefix("/v") else { continue }
                let versionAndPath = path.dropFirst(2)
                guard let slash = versionAndPath.firstIndex(of: "/"),
                      slash != versionAndPath.startIndex,
                      versionAndPath[..<slash].allSatisfy(\.isNumber) else { continue }
                var method = "GET"
                let window = offset > 0 ? String(lines[offset - 1]) + text : text
                if let methodRange = window.range(of: #"method: ""#) {
                    let after = window[methodRange.upperBound...]
                    if let end = after.firstIndex(of: "\"") { method = String(after[..<end]) }
                }
                let normalized = normalize(method: method, path: path)
                let components = path.split(separator: "/")
                let resourceIsDynamic = components.count > 1 && components[1].hasPrefix("\\(")
                let concatenated = String(afterQuote[afterQuote.index(after: closing)...])
                    .trimmingCharacters(in: .whitespaces).hasPrefix("+")
                if file.lastPathComponent != "ASCAssetLibrary.swift", resourceIsDynamic || concatenated {
                    let mapped = catalog.operations.filter { operation in
                        operation.method == method && operation.clientReferences.contains {
                            URL(fileURLWithPath: $0.file).lastPathComponent == file.lastPathComponent && $0.function == function
                        } && (resourceIsDynamic || operation.path.hasPrefix(path))
                    }
                    if !mapped.isEmpty {
                        called += mapped.map { (file.lastPathComponent, normalize(method: $0.method, path: $0.path), offset + 1) }
                        continue
                    }
                }
                let expanded = file.lastPathComponent == "ASCAssetLibrary.swift"
                    ? expandAssetRoute(normalized) : [normalized]
                called += expanded.map { (file.lastPathComponent, $0, offset + 1) }
            }
        }
        return called
    }

    @Test("the vendored surface index is present and plausible")
    func indexIsUsable() throws {
        let surface = try Self.publishedSurface()
        #expect(surface.count > 500)
        // Spot-check both a read and a write this tool depends on.
        #expect(surface.contains("GET /v1/apps"))
        #expect(surface.contains("PATCH /v1/reviewSubmissions/{}"))
    }

    @Test("every endpoint the client calls exists in Apple's published surface")
    func everyCallExists() throws {
        let surface = try Self.publishedSurface()
        let called = try Self.calledSurface()
        #expect(called.count > 40, "path extraction found suspiciously few calls")
        #expect(called.contains { $0.call == "GET /v2/sandboxTesters" })
        #expect(called.contains { $0.call == "POST /v1/appAssetLibraryImages" })
        #expect(called.contains { $0.call == "PATCH /v1/appAssetLibraryVideos/{}" })
        #expect(called.contains { $0.call == "DELETE /v1/appAssetLibraryImages/{}" })
        #expect(called.contains { $0.call == "GET /v1/apps/{}/performanceOverviews" })
        #expect(called.contains { $0.call == "GET /v2/appAvailabilities/{}/territoryAvailabilities" })
        #expect(called.contains { $0.call == "POST /v1/appCustomProductPages" })
        #expect(called.contains { $0.call == "POST /v2/appStoreVersionExperiments" })
        #expect(called.contains { $0.call == "PATCH /v2/appStoreVersionExperiments/{}" })
        #expect(called.contains { $0.call == "GET /v1/appCustomProductPageLocalizations/{}/placements" })
        #expect(called.contains { $0.call == "GET /v1/appStoreVersionExperimentTreatmentLocalizations/{}/placements" })
        var missing: [String] = []
        for entry in called where !surface.contains(entry.call) {
            missing.append("\(entry.file):\(entry.line) \(entry.call)")
        }
        #expect(missing.isEmpty, "not in Apple's published API surface:\n\(missing.joined(separator: "\n"))")
    }

    @Test("what does not exist, and what was only assumed not to")
    func pastAssumptionsArePinned() throws {
        let surface = try Self.publishedSurface()

        // An empty review submission draft cannot be deleted through the API.
        #expect(!surface.contains("DELETE /v1/reviewSubmissions/{}"))

        // v1 experiments exist but are deprecated; this tool calls v2 only.
        let called = try Self.calledSurface().map(\.call)
        #expect(!called.contains { $0.hasPrefix("POST /v1/appStoreVersionExperiments") && !$0.contains("Treatment") })

        // Phased release has write endpoints; `configure-phased-release` is
        // observe-only by design, not because of an API limitation.
        #expect(surface.contains("POST /v1/appStoreVersionPhasedReleases"))
        #expect(surface.contains("PATCH /v1/appStoreVersionPhasedReleases/{}"))
    }
}
