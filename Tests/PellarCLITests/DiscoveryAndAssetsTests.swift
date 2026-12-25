import ArgumentParser
import PellarCLI
import PellarCore
import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import Testing

@testable import PellarCLI

private final class DiscoveryLineBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String] = []

    func append(_ value: String) {
        lock.lock()
        values.append(value)
        lock.unlock()
    }

    var text: String {
        lock.lock()
        defer { lock.unlock() }
        return values.joined(separator: "\n")
    }
}

private struct DiscoveryCLIResult {
    let exitCode: Int32
    let stdout: String
    let stderr: String

    func envelope() throws -> Envelope {
        try JSONDecoder().decode(Envelope.self, from: Data(stdout.utf8))
    }
}

private func runDiscovery(
    root: ParsableCommand.Type,
    toolName: String,
    _ arguments: [String]
) async -> DiscoveryCLIResult {
    let out = DiscoveryLineBuffer()
    let err = DiscoveryLineBuffer()
    let exitCode = await CLIRunner.run(
        root: root,
        toolName: toolName,
        arguments: arguments,
        channels: .init(out: { out.append($0) }, err: { err.append($0) })
    )
    return .init(exitCode: exitCode, stdout: out.text, stderr: err.text)
}

private func object(_ value: JSONValue?) -> [String: JSONValue]? {
    guard case .object(let value)? = value else { return nil }
    return value
}

private func strings(_ value: JSONValue?) -> [String] {
    guard case .array(let values)? = value else { return [] }
    return values.compactMap { value in
        guard case .object(let row) = value, case .string(let path)? = row["path"] else { return nil }
        return path
    }
}

@Suite("command discovery and workflow guides")
struct DiscoveryAndGuideTests {
    @Test("release and reports catalogs expose registered routes and parameters")
    func catalogsReflectRoutes() async throws {
        let release = try await runDiscovery(
            root: PellarCommand.self, toolName: "pellar", ["commands", "--all", "--json"]
        ).envelope()
        let reports = try await runDiscovery(
            root: PellarCommand.self, toolName: "pellar", ["commands", "--path", "reports", "--json"]
        ).envelope()
        #expect(release.ok && reports.ok)
        let releasePaths = strings(object(release.data)?["commands"])
        let reportPaths = strings(object(reports.data)?["commands"])
        #expect(releasePaths.contains("assets screenshots prepare"))
        #expect(releasePaths.contains("plan create"))
        #expect(releasePaths.contains("reports list"))
        #expect(releasePaths.contains("reports doctor"))
        #expect(releasePaths.contains("reports requests list"))
        #expect(!reportPaths.contains("assets screenshots prepare"))

        let path = try await runDiscovery(
            root: PellarCommand.self, toolName: "pellar",
            ["commands", "--path", "assets screenshots prepare", "--json"]
        ).envelope()
        let parameters = object(path.data)?["parameters"]
        #expect(object(path.data)?["path"] == .string("assets screenshots prepare"))
        guard case .array(let parameterValues)? = parameters else {
            Issue.record("expected prepare parameters")
            return
        }
        let flags = parameterValues.compactMap { value -> String? in
            guard case .object(let row) = value, case .array(let names)? = row["names"] else { return nil }
            return names.compactMap { if case .string(let name) = $0 { return name }; return nil }.first
        }
        #expect(flags.contains("--locale"))
        #expect(flags.contains("--display-type"))
        #expect(flags.contains("--file"))
        #expect(flags.contains("--expected-size"))

        let search = try await runDiscovery(
            root: PellarCommand.self, toolName: "pellar",
            ["commands", "--search", "screenshot", "--json"]
        ).envelope()
        let searchPaths = strings(object(search.data)?["commands"])
        #expect(searchPaths.contains("assets screenshots prepare"))

        let unknown = await runDiscovery(
            root: PellarCommand.self, toolName: "pellar",
            ["commands", "--path", "assets screenshots missing", "--json"]
        )
        #expect(unknown.exitCode == 64)
        #expect(try unknown.envelope().error?.code == "usage_error")
    }

    @Test("market guide starts from public charts and reads Apple Ads only with consent")
    func marketGuide() async throws {
        let result = await runDiscovery(
            root: PellarCommand.self, toolName: "pellar",
            ["guide", "--topic", "market", "--json"]
        )
        let envelope = try result.envelope()
        #expect(result.exitCode == 0 && envelope.ok)
        let data = try #require(object(envelope.data))
        guard case .array(let reads)? = data["reads"], case .array(let steps)? = data["steps"],
              case .array(let boundaries)? = data["boundaries"] else {
            Issue.record("Missing market workflow")
            return
        }
        let paths = reads.compactMap { object($0)?["key"]?.adsString }
        #expect(paths.prefix(2) == ["market cross", "market leads"])
        for path in ["profiles list", "aso accounts", "market scan", "market report"] {
            #expect(paths.contains(path))
        }
        #expect(reads.contains { object($0)?["text"]?.adsString?.contains("--ads-directory") == true })
        let instructions = steps.compactMap(\.adsString).joined(separator: " ")
        for phrase in ["storefront", "market scan --country CODE --skip-charts --term WORDS --output sample.json",
                       "market report --snapshot sample.json", "sameSearch", "next field", "--genre GAMES", "add --games", "the same --genre or --games", "Agree with the user which ones to take apart",
                       "--profile", "--ads-directory", "--ad-account", "--period", "--all-terms", "unverified", "sample sizes"] {
            #expect(instructions.contains(phrase))
        }
        // Someone without an account must reach public leads before any step that reads one.
        let leads = try #require(instructions.range(of: "market cross --country CODE")?.lowerBound)
        let consent = try #require(instructions.range(of: "only when the user asked for it or agreed")?.lowerBound)
        let account = try #require(instructions.range(of: "--ad-account")?.lowerBound)
        #expect(leads < consent && consent < account)
        #expect(boundaries.contains { $0.adsString?.contains("requested or agreed to") == true })
    }

    @Test("topic guide states screenshot constraints and boundaries")
    func screenshotGuideIsActionable() async throws {
        let result = await runDiscovery(
            root: PellarCommand.self, toolName: "pellar",
            ["guide", "--topic", "screenshots", "--json"]
        )
        let envelope = try result.envelope()
        #expect(result.exitCode == 0 && envelope.ok)
        let data = try #require(object(envelope.data))
        #expect(data["topic"] == .string("screenshots"))
        guard case .array(let reads)? = data["reads"], case .array(let steps)? = data["steps"],
              case .array(let boundaries)? = data["boundaries"] else {
            Issue.record("screenshot guide omitted reads, steps or boundaries")
            return
        }
        let text = (reads + steps + boundaries).compactMap { if case .string(let value) = $0 { return value }; return nil }.joined(separator: " ")
        #expect(text.contains("--expected-size"))
        #expect(text.contains("alpha"))
        #expect(text.contains("deletes existing images"))

        let reports = try await runDiscovery(
            root: PellarCommand.self, toolName: "pellar",
            ["guide", "--topic", "reports", "--json"]
        ).envelope()
        #expect(reports.ok && object(reports.data)?["topic"] == .string("reports"))
        let unsupported = await runDiscovery(
            root: PellarCommand.self, toolName: "pellar",
            ["guide", "--topic", "missing-topic", "--json"]
        )
        #expect(unsupported.exitCode == 64)
        #expect(try unsupported.envelope().error?.code == "usage_error")
    }

    @Test("every catalog value-taking long option is in the scanner registry")
    func knownValueOptionsCoverCatalog() throws {
        let roots: [ParsableCommand.Type] = [PellarCommand.self]
        var discovered = Set<String>()
        func visit(_ command: CommandCatalog.Command) {
            for parameter in command.arguments ?? [] where parameter.kind == "option" {
                discovered.formUnion((parameter.names ?? []).map(\.flag).filter { $0.hasPrefix("--") })
            }
            for child in command.children { visit(child) }
        }
        for root in roots { visit(try CommandCatalog.load(root: root)) }
        #expect(discovered.isSubset(of: KnownValueOptions.all), "Missing: \(discovered.subtracting(KnownValueOptions.all))")
    }

    @Test("guide read paths resolve against each executable's catalog")
    func guideReadsResolve() throws {
        let cases: [(String, ParsableCommand.Type)] = [
            ("pellar", PellarCommand.self),
        ]
        for (tool, root) in cases {
            let catalog = try CommandCatalog.load(root: root)
            for topic in GuideTopic.available(for: tool) where !(tool == "pellar" && topic == .overview) {
                for read in WorkflowGuide.content(topic, tool: tool).reads {
                    #expect(throws: Never.self) {
                        _ = try CommandCatalog.resolve(read.path.split(separator: " ").map(String.init), in: catalog)
                    }
                }
            }
        }
    }
}

@Suite("screenshot asset preparation")
struct ScreenshotAssetPreparationTests {
    private func png(width: Int, height: Int, alpha: Bool = false) throws -> (URL, Data) {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = alpha
            ? CGImageAlphaInfo.premultipliedLast.rawValue
            : CGImageAlphaInfo.noneSkipLast.rawValue
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: colorSpace, bitmapInfo: bitmapInfo
        ) else {
            throw NSError(domain: "ScreenshotAssetPreparationTests", code: 1)
        }
        context.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.8, alpha: alpha ? 0.5 : 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        guard let image = context.makeImage() else {
            throw NSError(domain: "ScreenshotAssetPreparationTests", code: 1)
        }
        let bytes = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(bytes, "public.png" as CFString, 1, nil) else {
            throw NSError(domain: "ScreenshotAssetPreparationTests", code: 2)
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw NSError(domain: "ScreenshotAssetPreparationTests", code: 2)
        }
        let data = bytes as Data
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("sample-screenshot-\(UUID().uuidString).png")
        try data.write(to: url)
        return (url, data)
    }

    private func prepare(_ arguments: [String]) async throws -> (Int32, Envelope) {
        let result = await runDiscovery(
            root: PellarCommand.self, toolName: "pellar", arguments
        )
        return (result.exitCode, try result.envelope())
    }

    @Test("prepare emits ordered opaque PNG metadata and matching SHA-256")
    func validPNG() async throws {
        let (url, bytes) = try png(width: 32, height: 16)
        let (secondURL, secondBytes) = try png(width: 32, height: 16)
        defer {
            try? FileManager.default.removeItem(at: url)
            try? FileManager.default.removeItem(at: secondURL)
        }
        let (exit, envelope) = try await prepare([
            "assets", "screenshots", "prepare", "--locale", "en-US",
            "--display-type", "APP_IPHONE_67", "--file", url.path,
            "--file", secondURL.path,
            "--expected-size", "32x16", "--json",
        ])
        #expect(exit == 0 && envelope.ok)
        guard let data = object(envelope.data), let set = object(data["screenshotSet"]),
              case .array(let files)? = set["files"], files.count == 2,
              case .object(let file)? = files.first,
              case .array(let inspections)? = data["files"], inspections.count == 2,
              case .object(let inspection)? = inspections.first else {
            Issue.record("missing prepared screenshotSet file")
            return
        }
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        #expect(set["locale"] == .string("en-US"))
        #expect(set["displayType"] == .string("APP_IPHONE_67"))
        #expect(file["fileName"] == .string(url.lastPathComponent))
        #expect(file["sha256"] == .string(digest))
        let secondDigest = SHA256.hash(data: secondBytes).map { String(format: "%02x", $0) }.joined()
        #expect(files.dropFirst().compactMap { value -> JSONValue? in
            guard case .object(let row) = value else { return nil }; return row["sha256"]
        }.first == .string(secondDigest))
        #expect(inspection["width"] == .int(32))
        #expect(inspection["height"] == .int(16))
        #expect(data["dimensionsMatchSuppliedSizes"] == .bool(true))
        #expect(data["ascAcceptanceVerified"] == .bool(false))
    }

    @Test("prepare rejects dimensions, alpha, source bytes and duplicate files")
    func invalidAssets() async throws {
        let (wrongSize, _) = try png(width: 10, height: 10)
        let (alpha, _) = try png(width: 32, height: 16, alpha: true)
        let invalid = FileManager.default.temporaryDirectory
            .appendingPathComponent("sample-invalid-\(UUID().uuidString).png")
        try Data("not an image".utf8).write(to: invalid)
        defer {
            try? FileManager.default.removeItem(at: wrongSize)
            try? FileManager.default.removeItem(at: alpha)
            try? FileManager.default.removeItem(at: invalid)
        }

        let cases: [[String]] = [
            ["--file", wrongSize.path, "--expected-size", "32x16"],
            ["--file", alpha.path, "--expected-size", "32x16"],
            ["--file", invalid.path, "--expected-size", "32x16"],
            ["--file", wrongSize.path, "--file", wrongSize.path, "--expected-size", "10x10"],
        ]
        for extra in cases {
            let (exit, envelope) = try await prepare(
                ["assets", "screenshots", "prepare", "--locale", "en-US", "--display-type", "APP_IPHONE_67"]
                    + extra + ["--json"]
            )
            #expect(exit != 0)
            #expect(!envelope.ok)
            #expect(envelope.error != nil)
        }
    }
}
