import PellarASC
@testable import PellarCLI
import PellarCore
import Foundation
import Testing

private actor PhasedCLIWire: ASCTransporting {
    var mutations = 0
    var reads = 0
    var state = "ACTIVE"
    var refusal: Int?
    init(refusal: Int? = nil) { self.refusal = refusal }
    func send(_ request: ASCRequest) throws -> ASCResponse {
        func version(_ id: String) -> JSONValue {
            ["type": "appStoreVersions", "id": .string(id), "attributes": ["platform": "IOS", "versionString": id == "version-1" ? "2.0" : "1.0", "appVersionState": "READY_FOR_DISTRIBUTION"],
             "relationships": ["app": ["data": ["type": "apps", "id": "123"]], "build": ["data": ["type": "builds", "id": "build-1"]]]]
        }
        let value: JSONValue
        if request.method != "GET" {
            guard request.method == "PATCH", request.path == "/v1/appStoreVersionPhasedReleases/phase-1" else { throw URLError(.badURL) }
            mutations += 1; state = "PAUSED"
            value = ["data": ["type": "appStoreVersionPhasedReleases", "id": "phase-1", "attributes": ["phasedReleaseState": .string(state)]], "links": [:]]
        } else {
            reads += 1
            if mutations > 0, let status = refusal {
                refusal = nil
                return .init(statusCode: status, headers: ["retry-after": "90"])
            }
            switch request.path {
            case "/v1/apps/123": value = ["data": ["id": "123", "attributes": ["bundleId": "com.example.synthetic"]]]
            case "/v1/appStoreVersions/version-1": value = ["data": version("version-1")]
            case "/v1/apps/123/appStoreVersions": value = ["data": request.query["filter[versionString]"] != nil ? .array([version("version-1")]) : .array([version("version-0")])]
            case "/v1/builds/build-1": value = ["data": ["id": "build-1", "attributes": ["version": "20", "processingState": "VALID", "expired": false, "buildAudienceType": "APP_STORE_ELIGIBLE"]]]
            case "/v1/appStoreVersions/version-1/appStoreVersionPhasedRelease": value = ["data": ["type": "appStoreVersionPhasedReleases", "id": "phase-1", "attributes": ["phasedReleaseState": .string(state), "startDate": "2026-01-01T00:00:00Z", "currentDayNumber": 2, "totalPauseDuration": 0]]]
            default: throw URLError(.badURL)
            }
        }
        return .init(statusCode: 200, headers: ["content-type": "application/json"], body: try CanonicalJSON.data(for: value))
    }
}
@Suite("Phased CLI uses current registry and common authorization", .enabled(if: ProcessInfo.processInfo.environment["PELLAR_OPENAPI_SPEC_PATH"] != nil, "Requires the pinned external Apple schema"))
struct PhasedReleaseCommandTests {
    private func registry(_ root: URL, enabled: Bool) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let value: JSONValue = ["schemaVersion": "pellar/1.0.0", "id": "synthetic", "repository": ["host": "github.com", "path": "example/synthetic"],
            "xcode": ["kind": "project", "path": "Synthetic.xcodeproj", "scheme": "Synthetic", "configuration": "Release"],
            "expectedBundleIdentifier": "com.example.synthetic", "expectedTeamID": "SYNTHETIC1", "sourcePolicy": "AGENTS.md", "releaseEnabled": .bool(enabled), "ascAppID": "123"]
        try CanonicalJSON.data(for: value).write(to: root.appendingPathComponent("synthetic.json"))
    }
    private func run(_ arguments: [String], root: URL, wire: PhasedCLIWire) async throws -> Envelope {
        let lines = OutputLines()
        _ = await ASCOverrides.$environment.withValue(["HOME": "/nonexistent", "PELLAR_REGISTRY_DIR": root.path, "ASC_ISSUER_ID": "synthetic-issuer", "ASC_KEY_ID": "SYNTHKEY01", "ASC_PRIVATE_KEY_PATH": "/cannot-read-this.p8"]) {
            await ASCOverrides.$transport.withValue(wire) {
                await CLIRunner.run(root: PellarCommand.self, toolName: "pellar", arguments: arguments + ["--json", "--non-interactive"], channels: .init(out: lines.append, err: { _ in }))
            }
        }
        return try lines.envelope()
    }
    @Test("prepare, external grant and common apply work once; a changed real registry hold blocks before reads", arguments: ["hold", "success", "401", "403", "429"])
    func lifecycle(scenario: String) async throws {
        let hold = scenario == "hold"
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let registryURL = directory.appendingPathComponent("registry"), planURL = directory.appendingPathComponent("plan.json"), journalURL = directory.appendingPathComponent("journal.jsonl")
        try registry(registryURL, enabled: true)
        let wire = PhasedCLIWire(refusal: Int(scenario))
        let prepared = try await run(["phased-releases", "prepare", "--project", "synthetic", "--version-id", "version-1", "--action", "pause", "--output", planURL.path], root: registryURL, wire: wire)
        #expect(prepared.ok)
        let builder = try OfficialAPICatalog.bundled().requestBuilder(), plan = try APIMutationFiles.readPlan(at: planURL, builder: builder)
        #expect(plan.draft.schemaVersion == "pellar/1.1.0")
        #expect(try await run(["api", "plan", "show", "--plan", planURL.path], root: registryURL, wire: wire).ok)
        #expect(try await run(["api", "run", "start", "--plan", planURL.path, "--journal", journalURL.path], root: registryURL, wire: wire).ok)
        let store = APIMutationJournalStore(url: journalURL, builder: builder), journal = try store.load(plan: plan)
        let now = Date(), formatter = ISO8601DateFormatter(), grantURL = directory.appendingPathComponent("grant.json")
        let grant = APIMutationAuthorization(planHash: plan.planHash, runID: journal.runID, authorizationID: "phased-owner-confirmation", confirmationText: "Pause the exact already-public synthetic binary", authorizedAt: formatter.string(from: now.addingTimeInterval(-1)), expiresAt: formatter.string(from: now.addingTimeInterval(600)))
        try APIMutationFiles.writeAuthorization(grant, plan: plan, runID: journal.runID, at: now, to: grantURL)
        if hold { try registry(registryURL, enabled: false) }
        let priorReads = await wire.reads
        let arguments = ["api", "run", "apply", "--plan", planURL.path, "--journal", journalURL.path, "--authorization", grantURL.path, "--output", directory.appendingPathComponent("response.json").path]
        let applied = try await run(arguments, root: registryURL, wire: wire)
        #expect(applied.ok == !hold)
        if hold {
            #expect(await wire.reads == priorReads)
            #expect(await wire.mutations == 0)
            #expect(try store.load(plan: plan).status == "awaiting_authorization")
        } else {
            #expect(await wire.mutations == 1)
            #expect(try store.load(plan: plan).status == "http_succeeded")
            if let status = Int(scenario) {
                let data = try #require(applied.data)
                #expect(try APIJSONPointer.value(in: data, at: "/nextAction/kind") == "blocked")
                #expect(try APIJSONPointer.value(in: data, at: "/businessObservation/httpStatus") == .int(status))
                if status == 429 {
                    #expect(try APIJSONPointer.value(in: data, at: "/businessObservation/retryAfterSeconds") == 90)
                }
                #expect(try !store.load(plan: plan).businessReadbackVerified)
            }
            let observed = try await run(["api", "run", "observe", "--plan", planURL.path, "--journal", journalURL.path],
                root: registryURL, wire: wire)
            #expect(observed.ok)
            #expect(observed.data?[ads: "businessObservation"][ads: "state"] == "matched")
            let replay = try await run(arguments, root: registryURL, wire: wire)
            #expect(!replay.ok)
            #expect(await wire.mutations == 1)
        }
    }
    @Test("invalid phased actions and identifiers fail without ASC reads")
    func invalidInputs() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString), wire = PhasedCLIWire()
        for arguments in [["--action", "reset", "--version-id", "version-1"], ["--action", "pause", "--version-id", "../other"]] {
            let result = try await run(["phased-releases", "prepare", "--project", "synthetic", "--output", root.appendingPathComponent("plan.json").path] + arguments, root: root, wire: wire)
            #expect(!result.ok && result.error?.code == "usage_error")
        }
        #expect(await wire.reads == 0)
    }
}
