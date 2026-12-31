import Foundation
import PellarASC
import PellarCLI
import PellarCore
import Testing

private actor StopWire: ASCTransporting {
    private(set) var writes: [ASCRequest] = []
    func send(_ request: ASCRequest) throws -> ASCResponse {
        guard request.path == "/v2/appStoreVersionExperiments/exp-1" else { throw URLError(.badURL) }
        if request.method == "PATCH" { writes.append(request) }
        else if request.method != "GET" || request.query["include"] != "app" { throw URLError(.badURL) }
        let resource: JSONValue = ["data": ["type": "appStoreVersionExperiments", "id": "exp-1",
            "attributes": ["state": writes.isEmpty ? "APPROVED" : "STOPPED", "startDate": "2024-08-02T01:02:03.000Z"],
            "relationships": ["app": ["data": ["type": "apps", "id": "app-1"]]]]]
        return .init(statusCode: 200, body: try CanonicalJSON.data(for: resource))
    }
}

@Suite("PPO experiment stop preparation and isolated consent")
struct PPOStopCommandTests {
    @Test("CLI seals the observed experiment and signer, previews irreversible impact and dispatches a single started=false PATCH")
    func lifecycle() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let wire = StopWire()
        func run(_ args: [String], key: String = "SYNTHKEY01") async throws -> Envelope {
            let out = OutputLines()
            _ = await ASCOverrides.$environment.withValue(["HOME": root.path, "ASC_KEY_KIND": "individual",
                "ASC_KEY_ID": key, "ASC_PRIVATE_KEY_PATH": "/invalid/synthetic.p8"]) {
                await ASCOverrides.$transport.withValue(wire) {
                    await CLIRunner.run(root: PellarCommand.self, toolName: "pellar", arguments: args + ["--json", "--non-interactive"],
                        channels: .init(out: out.append, err: { _ in }))
                }
            }
            return try out.envelope()
        }
        let file = root.appendingPathComponent("plan.json"), journal = root.appendingPathComponent("journal.jsonl")
        let prepare = ["experiments", "stop-prepare", "--experiment", "exp-1", "--output", file.path, "--app"]
        let foreign = try await run(prepare + ["other"])
        #expect(!foreign.ok)
        let prepared = try await run(prepare + ["app-1"])
        try #require(prepared.ok)
        #expect(prepared.data?[ads: "remoteWrites"] == false && prepared.data?[ads: "irreversible"] == true)
        let plan = try ProductPageFiles.readPlan(file)
        let stop = try #require(plan.draft.operations.first?.stop)
        #expect(stop.identity == .individual(keyID: "SYNTHKEY01"))
        let records = ["--plan", file.path, "--journal", journal.path]
        let started = try await run(["product-pages", "run", "start"] + records)
        try #require(started.ok)
        let template = try await run(["product-pages", "plan", "authorization-template", "--action", ProductPageAction.stopExperiment.rawValue] + records)
        let shown = try await run(["product-pages", "plan", "show"] + records)
        for envelope in [prepared, shown, template] {
            try #require(envelope.ok)
            #expect(envelope.data?[ads: "requiresDirectConfirmation"] == true)
            #expect(envelope.data?[ads: "customerVisible"] == true)
            #expect(envelope.data?[ads: "irreversible"] == true)
            #expect(envelope.data?[ads: "liveVerified"] == false)
            #expect(envelope.data?[ads: "remoteSemantics"] == "requires_terminal_readback")
            let preview = try #require(envelope.data?[ads: "preview"].adsArray?.last?.adsString)
            #expect(preview.contains("cannot be restarted"))
            #expect(preview.contains("not verified this stop on live App Store Connect"))
        }
        #expect(await wire.writes.isEmpty)
        let store = ProductPageJournalStore(url: journal)
        let initial = try store.load(plan: plan)
        let now = Date(), formatter = ISO8601DateFormatter()
        let grant = ProductPageAuthorization(planHash: plan.planHash, runID: initial.runID, entries: [
            .init(authorizationID: "synthetic-stop", action: .stopExperiment, confirmationText: "Stop only this synthetic experiment.",
                  authorizedAt: formatter.string(from: now.addingTimeInterval(-10)),
                  expiresAt: formatter.string(from: now.addingTimeInterval(300)),
                  scopeSHA256: try ProductPageAuthorization.scope(plan: plan, action: .stopExperiment))])
        let grantURL = root.appendingPathComponent("grant.json")
        try ProductPageFiles.write(grant, to: grantURL)
        let resume = ["product-pages", "run", "resume", "--authorization", grantURL.path] + records
        let otherKey = try await run(resume, key: "SYNTHKEY02")
        #expect(!otherKey.ok)
        #expect(await wire.writes.isEmpty)
        #expect(try store.load(plan: plan).events.count == 1)
        let applied = try await run(resume)
        try #require(applied.ok)
        #expect(try store.load(plan: plan).finished)
        _ = try await run(["product-pages", "run", "reconcile"] + records)
        let requests = await wire.writes
        #expect(requests.count == 1)
        let body = try #require(requests.first?.body)
        let json = try CanonicalJSON.value(from: body)
        #expect(json == ["data": ["type": "appStoreVersionExperiments", "id": "exp-1", "attributes": ["started": false]]])
    }
}
