import Foundation
import PellarASC
import PellarCLI
import PellarCore
import Testing

@Suite("Default trial dates in private API receipts",
       .enabled(if: ProcessInfo.processInfo.environment["PELLAR_OPENAPI_SPEC_PATH"] != nil, "Requires the pinned external Apple schema"))
struct DefaultTrialReceiptTests {
    enum Outcome: CaseIterable, Sendable { case immediate, delayed, differentDate, differentID, missingTerms, missingDate, unexpectedPoint, conflictingRead }

    @Test("A server-selected trial date is verified only against the exact creation receipt", arguments: Outcome.allCases)
    func defaultStart(_ outcome: Outcome) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let territory: JSONValue = ["data": ["type": "territories", "id": "USA"]]
        func terms(_ start: JSONValue) -> JSONValue {
            ["offerMode": "FREE_TRIAL", "duration": "TWO_WEEKS", "numberOfPeriods": 1,
             "targetSubscriptionPlanType": "UPFRONT", "startDate": start, "endDate": .null]
        }
        let input = APIOperationInput(operationID: "subscriptionIntroductoryOffers_createInstance", body: ["data": [
            "type": "subscriptionIntroductoryOffers", "attributes": terms(.null),
            "relationships": ["subscription": ["data": ["type": "subscriptions", "id": "sub-1"]], "territory": territory],
        ]])
        func receipt(_ date: JSONValue) throws -> Data {
            var row: [String: JSONValue] = ["type": "subscriptionIntroductoryOffers", "id": "trial-1"]
            if outcome != .missingTerms { row["attributes"] = terms(outcome == .missingDate ? .null : date) }
            if outcome == .unexpectedPoint {
                row["relationships"] = ["subscriptionPricePoint": ["data": ["type": "subscriptionPricePoints", "id": "other"]]]
            }
            let document: JSONValue = [
                "data": .object(row),
                "links": ["self": "https://example.invalid/v1/subscriptionIntroductoryOffers/trial-1"],
            ]
            return try CanonicalJSON.data(for: document)
        }
        let bytes = try receipt("2027-01-01")
        let row: JSONValue = [
            "type": "subscriptionIntroductoryOffers", "id": outcome == .differentID ? "trial-2" : "trial-1",
            "attributes": terms(outcome == .differentDate ? "2027-01-02" : "2027-01-01"),
            "relationships": ["territory": territory, "subscriptionPricePoint": ["data": outcome == .conflictingRead
                ? ["type": "subscriptionPricePoints", "id": "other"] : .null]],
        ]
        let headers = ["content-type": "application/json"]
        func page(_ rows: [JSONValue]) throws -> ASCResponse {
            let document: JSONValue = ["data": .array(rows), "meta": ["paging": ["total": .int(rows.count)]],
                                       "links": ["self": "https://api.appstoreconnect.apple.com/v1/subscriptions/sub-1/introductoryOffers"]]
            return ASCResponse(statusCode: 200, headers: headers, body: try CanonicalJSON.data(for: document))
        }
        let created = ASCResponse(statusCode: 201, headers: headers, body: bytes)
        let visible = try page([row])
        let wire = ScriptedTransport([created, outcome == .delayed ? try page([]) : visible, visible, visible])
        let environment = ["HOME": root.path, "ASC_ISSUER_ID": "synthetic-issuer", "ASC_KEY_ID": "SYNTHKEY01",
                           "ASC_PRIVATE_KEY_PATH": "/never-read.p8"]
        func invoke(_ arguments: [String]) async throws -> Envelope {
            let lines = OutputLines()
            _ = await ASCOverrides.$environment.withValue(environment) {
                await ASCOverrides.$transport.withValue(wire) {
                    await CLIRunner.run(root: PellarCommand.self, toolName: "pellar",
                        arguments: arguments + ["--json", "--non-interactive"], channels: .init(out: lines.append, err: { _ in }))
                }
            }
            return try lines.envelope()
        }
        let request = root.appendingPathComponent("request.json"), planURL = root.appendingPathComponent("plan.json")
        let journal = root.appendingPathComponent("journal.jsonl"), grantURL = root.appendingPathComponent("grant.json")
        let output = root.appendingPathComponent("receipt.json"), other = root.appendingPathComponent("other.json")
        let selection = ["--plan", planURL.path, "--journal", journal.path]
        try SecureLocalFile.writePrivate(CanonicalJSON.data(for: input), to: request.path)
        let planned = try await invoke(["api", "plan", "create", "--input", request.path, "--output", planURL.path])
        try #require(planned.ok)
        let started = try await invoke(["api", "run", "start"] + selection)
        try #require(started.ok)
        let builder = try OfficialAPICatalog.bundled().requestBuilder()
        let plan = try APIMutationFiles.readPlan(at: planURL, builder: builder)
        let store = APIMutationJournalStore(url: journal, builder: builder)
        let runID = try store.load(plan: plan).runID
        let now = Date(), formatter = ISO8601DateFormatter()
        let grant = APIMutationAuthorization(planHash: plan.planHash, runID: runID, authorizationID: "trial-consent",
            confirmationText: "Create a two-week US free trial for sub-1 UPFRONT with the default start date and no end date.",
            authorizedAt: formatter.string(from: now.addingTimeInterval(-5)), expiresAt: formatter.string(from: now.addingTimeInterval(600)))
        try APIMutationFiles.writeAuthorization(grant, plan: plan, runID: runID, at: now, to: grantURL)
        let apply = ["api", "run", "apply", "--authorization", grantURL.path] + selection
        let missing = try await invoke(apply)
        #expect(!missing.ok)
        #expect(wire.requests.isEmpty)
        #expect(try store.load(plan: plan).status == "awaiting_authorization")
        let result = try await invoke(apply + ["--output", output.path])
        let applied = try #require(result.data)
        #expect(try APIJSONPointer.value(in: applied, at: "/businessObservation/state") == (outcome == .immediate ? "matched" : "unknown"))
        #expect(try store.load(plan: plan).businessReadbackVerified == (outcome == .immediate))
        #expect(try Data(contentsOf: output) == bytes)
        if [.missingTerms, .missingDate, .unexpectedPoint].contains(outcome) {
            #expect(try APIJSONPointer.value(in: applied, at: "/nextAction/kind") == "blocked")
            guard case .object(let action) = try APIJSONPointer.value(in: applied, at: "/nextAction") else {
                Issue.record("Expected manual reconciliation"); return
            }
            #expect(action["command"] == nil && action["reason"] != nil)
            let rejected = try await invoke(["api", "run", "observe", "--response", output.path] + selection)
            #expect(!rejected.ok)
            #expect(try await !invoke(apply).ok)
            #expect(wire.requests.map(\.method) == ["POST"])
            return
        }
        #expect(wire.requests.map(\.method) == ["POST", "GET"])
        if outcome != .immediate {
            let observe = ["api", "run", "observe"] + selection
            guard case .array(let argv) = try APIJSONPointer.value(in: applied, at: "/nextAction/command") else {
                Issue.record("Missing observation continuation")
                return
            }
            #expect(Array(argv.suffix(2)) == ["--response", .string(output.path)])
            let different = try receipt("2027-01-02")
            #expect(different.count == bytes.count && different != bytes)
            try SecureLocalFile.writePrivate(different, to: other.path)
            let before = wire.requests
            #expect(try await !invoke(observe + ["--response", other.path]).ok)
            #expect(wire.requests == before)
            if outcome == .delayed {
                let plain = try await invoke(observe)
                let facts = try #require(plain.data)
                #expect(try APIJSONPointer.value(in: facts, at: "/businessObservation/state") == "unknown")
                #expect(try !store.load(plan: plan).businessReadbackVerified)
                #expect(wire.requests == before)
                #expect(try APIJSONPointer.value(in: facts, at: "/nextAction/kind") == "blocked")
            }
            let count = wire.requests.count
            let rechecked = try await invoke(observe + ["--response", output.path])
            let facts = try #require(rechecked.data)
            #expect(wire.requests.count == count + 1)
            #expect(try APIJSONPointer.value(in: facts, at: "/businessObservation/state") == (outcome == .delayed ? "matched" : "unknown"))
            #expect(try store.load(plan: plan).businessReadbackVerified == (outcome == .delayed))
        }
        let sent = wire.requests
        #expect(sent.first?.path == "/v1/subscriptionIntroductoryOffers")
        #expect(sent.dropFirst().allSatisfy { $0.method == "GET" && $0.path == "/v1/subscriptions/sub-1/introductoryOffers" })
        #expect(try await !invoke(apply).ok)
        #expect(wire.requests == sent)
    }
}
