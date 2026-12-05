import Foundation
import Testing
import PellarCore
import PellarASC
@testable import PellarCLI

private actor SettingsNetworkTrap: ASCTransporting {
    var calls = 0
    func send(_ request: ASCRequest) throws -> ASCResponse { calls += 1; throw URLError(.notConnectedToInternet) }
}

@Suite("Settings CLI never calls account endpoints or authorizes release")
struct AppleSettingsCommandTests {
    @Test("check mode returns a structured gap without updating the pinned source", .enabled(if: ProcessInfo.processInfo.environment["PELLAR_OPENAPI_SPEC_PATH"] != nil, "Requires the pinned external Apple schema"))
    func checkMode() async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("settings-spec-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: path) }
        try Data(#"{"openapi":"3.0.1","info":{"version":"synthetic"},"paths":{},"components":{"schemas":{}}}"#.utf8).write(to: path)
        let relative = String(repeating: "../", count: FileManager.default.currentDirectoryPath.split(separator: "/").count) + path.path.dropFirst()
        let result = try await run(["diff", "--spec", relative, "--check"])
        #expect(!result.ok && result.error?.code == "interaction_required")
        guard case .object(let details)? = result.error?.details else { Issue.record("missing structured gaps"); return }
        #expect(details["coverageReviewRequired"] == true)
        #expect(details["authorized"] == false)
        #expect(details["credentialAccess"] == false)
        #expect(try OfficialAPICatalog.bundled().metadata["specVersion"] == "4.6.1")
    }
    @Test("a newer Apple file that only changes info is never a pinned baseline that certifies itself", .enabled(if: ProcessInfo.processInfo.environment["PELLAR_OPENAPI_SPEC_PATH"] != nil, "Requires the pinned external Apple schema"))
    func newerBaselineNeverCertifiesItself() async throws {
        let pinned = try Data(contentsOf: URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["PELLAR_OPENAPI_SPEC_PATH"])))
        var document = try #require(try JSONSerialization.jsonObject(with: pinned) as? [String: Any])
        var info = try #require(document["info"] as? [String: Any])
        info["version"] = "99.0"
        document["info"] = info
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("settings-newer-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let newer = directory.appendingPathComponent("newer.json")
        try JSONSerialization.data(withJSONObject: document).write(to: newer)
        let environment = ["HOME": directory.resolvingSymlinksInPath().path, "PELLAR_OPENAPI_SPEC_PATH": newer.path]
        let list = try await OfficialAPIOverrides.$environment.withValue(environment) { try await run(["list", "--limit", "1"]) }
        #expect(list.ok)
        guard case .object(let data)? = list.data else { Issue.record("missing report"); return }
        #expect(data["specificationPinned"] == false)
        let diff = try await OfficialAPIOverrides.$environment.withValue(environment) { try await run(["diff", "--spec", newer.path, "--check"]) }
        #expect(!diff.ok && diff.error?.code == "interaction_required")
        guard case .object(let details)? = diff.error?.details else { Issue.record("missing structured gaps"); return }
        #expect(details["coverageReviewRequired"] == true && details["baselineSpecificationPinned"] == false)
    }
    private func run(_ args: [String]) async throws -> Envelope {
        let output = OutputLines(), trap = SettingsNetworkTrap()
        _ = await OfficialSpecificationDownload.$fetch.withValue({ _ in
            Issue.record("Settings fixture attempted a schema download")
            throw URLError(.notConnectedToInternet)
        }) {
            await ASCOverrides.$environment.withValue(["HOME": "/nonexistent", "ASC_PRIVATE_KEY_PATH": "/unreadable"]) {
                await ASCOverrides.$transport.withValue(trap) {
                    await CLIRunner.run(root: PellarCommand.self, toolName: "pellar", arguments: ["settings"] + args + ["--json", "--non-interactive"], channels: .init(out: output.append, err: { _ in }))
                }
            }
        }
        #expect(await trap.calls == 0)
        return try output.envelope()
    }
    @Test("inventory and gaps need neither app identity nor credentials", .enabled(if: ProcessInfo.processInfo.environment["PELLAR_OPENAPI_SPEC_PATH"] != nil, "Requires the pinned external Apple schema"), arguments: [["list", "--limit", "1"], ["gaps", "--search", "medical"], ["list", "--offset", String(Int.max)]])
    func offline(arguments: [String]) async throws {
        let result = try await run(arguments)
        #expect(result.ok)
        guard case .object(let data)? = result.data else { Issue.record("missing report"); return }
        #expect(data["networkRequests"] == false && data["credentialAccess"] == false)
        #expect(data["releaseReadiness"] == "not_evaluated" && data["currentValues"] == "not_read")
    }
    @Test("invalid paging and missing candidates are refused", arguments: [["list", "--limit", "0"], ["list", "--offset", "-1"], ["diff"]])
    func refuses(arguments: [String]) async throws {
        let result = try await OfficialAPIOverrides.$environment.withValue(["HOME": "/nonexistent"]) {
            try await run(arguments)
        }
        #expect(!result.ok && result.error?.code == "usage_error")
    }
    @Test("malformed candidate files return an explicit input error", .enabled(if: ProcessInfo.processInfo.environment["PELLAR_OPENAPI_SPEC_PATH"] != nil, "Requires the pinned external Apple schema"))
    func malformedCandidate() async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("settings-invalid-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: path) }
        try Data("invalid-json".utf8).write(to: path)
        let result = try await run(["diff", "--spec", path.path])
        #expect(!result.ok && result.error?.code == "usage_error")
    }
}
