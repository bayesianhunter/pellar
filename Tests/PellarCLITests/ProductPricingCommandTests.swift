import Foundation
import PellarASC
import PellarCLI
import PellarCore
import Testing

@Suite("Product pricing and offer codes through the official API", .enabled(if: ProcessInfo.processInfo.environment["PELLAR_OPENAPI_SPEC_PATH"] != nil, "Requires the pinned external Apple schema"))
struct ProductPricingCommandTests {
    enum Outcome: CaseIterable, Sendable { case immediate, delayed, denied, lost, readDenied, throttled, unspecifiedPlan }

    private func run(_ arguments: [String], root: URL, wire: ScriptedTransport,
                     key: String = "SYNTHKEY01", privateCode: String? = nil) async throws -> Envelope {
        let lines = OutputLines(), errors = OutputLines()
        let environment = ["HOME": root.path, "ASC_ISSUER_ID": "synthetic-issuer", "ASC_KEY_ID": key, "ASC_PRIVATE_KEY_PATH": "/never-read.p8"]
        _ = await ASCOverrides.$environment.withValue(environment) {
            await ASCOverrides.$transport.withValue(wire) {
                await CLIRunner.run(root: PellarCommand.self, toolName: "pellar", arguments: arguments + ["--json", "--non-interactive"],
                    channels: .init(out: lines.append, err: errors.append))
            }
        }
        if let privateCode {
            #expect(!lines.text.contains(privateCode) && !errors.text.contains(privateCode))
        }
        return try lines.envelope()
    }

    @Test("A delayed batch uses the journal receipt and downloads codes only on an explicit private CSV read")
    func oneTimeCodes() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let type = "subscriptionOfferCodeOneTimeUseCodes"
        let terms: [String: JSONValue] = ["numberOfCodes": 500, "expirationDate": "2030-01-01", "environment": "SANDBOX"]
        let input = APIOperationInput(operationID: type + "_createInstance", body: ["data": [
            "type": .string(type), "attributes": .object(terms),
            "relationships": ["offerCode": ["data": ["type": "subscriptionOfferCodes", "id": "offer-1"]]],
        ]])
        func batch(_ id: String) -> JSONValue {
            ["type": .string(type), "id": .string(id), "attributes": .object(terms.merging(["active": true]) { _, value in value })]
        }
        let code = "SYNTHETIC-PRIVATE-CODE", csv = root.appendingPathComponent("codes.csv")
        let bytes = Data(("Code\n" + code + "\n").utf8)
        func batchPage(_ rows: [JSONValue]) throws -> ASCResponse {
            let page: JSONValue = ["data": .array(rows), "meta": ["paging": ["total": .int(rows.count)]]]
            return ASCResponse(statusCode: 200, body: try CanonicalJSON.data(for: page))
        }
        let wire = ScriptedTransport([
            .init(statusCode: 201, body: try CanonicalJSON.data(for: ["data": batch("new")])),
            try batchPage([batch("old")]),
            try batchPage([batch("old"), batch("new")]),
            .init(statusCode: 200, headers: ["content-type": "text/csv"], body: bytes),
        ])
        func invoke(_ arguments: [String]) async throws -> Envelope {
            try await run(arguments, root: root, wire: wire, privateCode: code)
        }
        let request = root.appendingPathComponent("create.json"), planURL = root.appendingPathComponent("plan.json")
        let journalURL = root.appendingPathComponent("journal.jsonl"), grantURL = root.appendingPathComponent("grant.json")
        let selection = ["--plan", planURL.path, "--journal", journalURL.path]
        try SecureLocalFile.writePrivate(CanonicalJSON.data(for: input), to: request.path)
        let planned = try await invoke(["api", "plan", "create", "--input", request.path, "--output", planURL.path])
        try #require(planned.ok)
        let started = try await invoke(["api", "run", "start"] + selection)
        try #require(started.ok)
        let builder = try OfficialAPICatalog.bundled().requestBuilder()
        let plan = try APIMutationFiles.readPlan(at: planURL, builder: builder)
        let store = APIMutationJournalStore(url: journalURL, builder: builder)
        let runID = try store.load(plan: plan).runID
        let now = Date(), formatter = ISO8601DateFormatter()
        let grant = APIMutationAuthorization(planHash: plan.planHash, runID: runID, authorizationID: "code-consent",
            confirmationText: "Generate one batch of 500 sandbox codes for offer-1", authorizedAt: formatter.string(from: now.addingTimeInterval(-5)),
            expiresAt: formatter.string(from: now.addingTimeInterval(600)))
        try APIMutationFiles.writeAuthorization(grant, plan: plan, runID: runID, at: now, to: grantURL)
        let apply = ["api", "run", "apply", "--authorization", grantURL.path] + selection
        let pending = try await invoke(apply)
        let receipt = try #require(pending.data)
        #expect(try APIJSONPointer.value(in: receipt, at: "/businessObservation/state") == "unknown")
        #expect(try APIJSONPointer.value(in: receipt, at: "/createdOfferResourceID") == "new")
        #expect(try store.load(plan: plan).createdResourceID == "new")
        #expect(try store.load(plan: plan).events[0].evidence["schema_version"] == "pellar/api-mutations/1.1.0")
        #expect(try await !invoke(apply).ok)
        let observed = try await invoke(["api", "run", "observe"] + selection)
        let result = try #require(observed.data)
        #expect(try APIJSONPointer.value(in: result, at: "/businessObservation/state") == "matched")
        #expect(try store.load(plan: plan).businessReadbackVerified)
        let readInput = try APIJSONPointer.value(in: result, at: "/businessObservation/valuesReadInput")
        let path = root.appendingPathComponent("read.json").path
        try SecureLocalFile.writePrivate(CanonicalJSON.data(for: readInput), to: path)
        #expect(wire.requests.map(\.method) == ["POST", "GET", "GET"])
        #expect(wire.requests.dropFirst().allSatisfy { $0.path == "/v1/subscriptionOfferCodes/offer-1/oneTimeUseCodes" })
        let read = ["api", "read", "--input", path, "--output", csv.path]
        let downloaded = try await invoke(read)
        try #require(downloaded.ok)
        #expect(try await !invoke(read).ok)
        #expect(wire.requests.count == 4)
        let download = try #require(wire.requests.last)
        #expect(download.method == "GET" && download.path == "/v1/" + type + "/new/values" && download.accept == "text/csv")
        #expect(try Data(contentsOf: csv) == bytes)
        let mode = try #require(try FileManager.default.attributesOfItem(atPath: csv.path)[.posixPermissions] as? NSNumber)
        #expect(mode.intValue & 0o777 == 0o600)
        #expect(try !String(contentsOf: journalURL, encoding: .utf8).contains(code))
    }

    @Test("An exact grant sends one price, observes with the same key and respects ASC denial",
          arguments: Outcome.allCases)
    func subscriptionPrice(_ outcome: Outcome) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let point: JSONValue = ["data": ["type": "subscriptionPricePoints", "id": "point-1"]]
        let attributes: JSONValue = outcome == .unspecifiedPlan ? ["startDate": .null] : ["planType": "UPFRONT", "startDate": .null]
        let input = APIOperationInput(operationID: "subscriptionPrices_createInstance", body: ["data": [
            "type": "subscriptionPrices", "attributes": attributes,
            "relationships": ["subscription": ["data": ["type": "subscriptions", "id": "sub-1"]], "subscriptionPricePoint": point],
        ]])
        let price: JSONValue = ["type": "subscriptionPrices", "id": "price-1",
            "attributes": ["planType": "UPFRONT", "startDate": .null, "preserved": false],
            "relationships": ["subscriptionPricePoint": point, "territory": ["data": ["type": "territories", "id": "USA"]]]]
        let created = ASCResponse(statusCode: 201, body: try CanonicalJSON.data(for: ["data": price]))
        func pricePage(_ rows: [JSONValue]) throws -> ASCResponse {
            let page: JSONValue = ["data": .array(rows), "meta": ["paging": ["total": .int(rows.count)]]]
            return ASCResponse(statusCode: 200, body: try CanonicalJSON.data(for: page))
        }
        let matched = try pricePage([price])
        let wire: ScriptedTransport
        switch outcome {
        case .readDenied: wire = ScriptedTransport([created, .init(statusCode: 403)])
        case .throttled: wire = ScriptedTransport([created, .init(statusCode: 429, headers: ["retry-after": "90"])])
        case .lost: wire = ScriptedTransport([.init(statusCode: 503), matched])
        case .unspecifiedPlan: wire = ScriptedTransport([created])
        case .immediate: wire = ScriptedTransport([created, matched])
        case .delayed: wire = ScriptedTransport([created, try pricePage([]), matched])
        case .denied: wire = ScriptedTransport([.init(statusCode: 403, body: Data(#"{"errors":[{"status":"403","code":"FORBIDDEN_ERROR"}]}"#.utf8))])
        }
        func invoke(_ arguments: [String], key: String = "SYNTHKEY01") async throws -> Envelope {
            try await run(arguments, root: root, wire: wire, key: key)
        }
        let request = root.appendingPathComponent("input.json"), planURL = root.appendingPathComponent("plan.json")
        let journalURL = root.appendingPathComponent("journal.jsonl"), grantURL = root.appendingPathComponent("grant.json")
        try SecureLocalFile.writePrivate(CanonicalJSON.data(for: input), to: request.path)
        let selection = ["--plan", planURL.path, "--journal", journalURL.path]
        let planned = try await invoke(["api", "plan", "create", "--input", request.path, "--output", planURL.path])
        try #require(planned.ok)
        let preview = try await invoke(["api", "plan", "show", "--plan", planURL.path])
        let data = try #require(preview.data)
        #expect(try APIJSONPointer.value(in: data, at: "/executionRoute/kind") == "exact_plan")
        #expect(try APIJSONPointer.value(in: data, at: "/plan/draft/input/body") == input.body)
        #expect(try APIJSONPointer.value(in: data, at: "/requiresDirectConfirmation") == true)
        let started = try await invoke(["api", "run", "start"] + selection)
        try #require(started.ok)
        #expect(try await !invoke(["api", "run", "apply"] + selection).ok)
        let builder = try OfficialAPICatalog.bundled().requestBuilder()
        let plan = try APIMutationFiles.readPlan(at: planURL, builder: builder)
        let store = APIMutationJournalStore(url: journalURL, builder: builder)
        let runID = try store.load(plan: plan).runID
        let now = Date(), formatter = ISO8601DateFormatter()
        let grant = APIMutationAuthorization(planHash: plan.planHash, runID: runID, authorizationID: "price-consent",
            confirmationText: "Set sub-1 UPFRONT to point-1 immediately", authorizedAt: formatter.string(from: now.addingTimeInterval(-5)),
            expiresAt: formatter.string(from: now.addingTimeInterval(600)))
        try APIMutationFiles.writeAuthorization(grant, plan: plan, runID: runID, at: now, to: grantURL)
        let apply = ["api", "run", "apply", "--authorization", grantURL.path] + selection
        #expect(try await !invoke(apply, key: "SYNTHKEY02").ok)
        #expect(wire.requests.isEmpty)
        let result = try await invoke(apply)
        let sent = try #require(wire.requests.first)
        #expect(sent.method == "POST" && sent.path == "/v1/subscriptionPrices")
        let payload = try #require(sent.body)
        #expect(try CanonicalJSON.value(from: payload) == input.body)
        if outcome == .denied {
            #expect(result.error?.code == "authorization_error")
            let details = try #require(result.error?.details)
            #expect(try APIJSONPointer.value(in: details, at: "/httpStatus") == 403)
            #expect(try APIJSONPointer.value(in: details, at: "/operationID") == .string(input.operationID))
            #expect(try store.load(plan: plan).status == "http_rejected")
            #expect(wire.requests.count == 1)
        } else if outcome == .lost {
            #expect(!result.ok)
            let observed = try await invoke(["api", "run", "observe"] + selection)
            let data = try #require(observed.data)
            #expect(try APIJSONPointer.value(in: data, at: "/businessObservation/state") == "matched")
            #expect(try APIJSONPointer.value(in: data, at: "/nextAction/kind") == "blocked")
            #expect(try store.load(plan: plan).status == "unknown")
            #expect(wire.requests.map(\.method) == ["POST", "GET"])
        } else if [.readDenied, .throttled, .unspecifiedPlan].contains(outcome) {
            let data = try #require(result.data)
            #expect(try APIJSONPointer.value(in: data, at: "/status") == "http_succeeded")
            #expect(try APIJSONPointer.value(in: data, at: "/businessObservation/state") == "unknown")
            #expect(try APIJSONPointer.value(in: data, at: "/nextAction/kind") == "blocked")
            #expect(try !store.load(plan: plan).businessReadbackVerified)
            if outcome == .unspecifiedPlan {
                #expect(wire.requests.count == 1)
            } else {
                #expect(wire.requests.map(\.method) == ["POST", "GET"])
                let status = try APIJSONPointer.value(in: data, at: "/businessObservation/httpStatus")
                #expect(status == (outcome == .throttled ? 429 : 403))
                if outcome == .throttled {
                    #expect(try APIJSONPointer.value(in: data, at: "/businessObservation/retryAfterSeconds") == 90)
                }
            }
        } else {
            let output = try #require(result.data)
            #expect(try APIJSONPointer.value(in: output, at: "/status") == "http_succeeded")
            let state = try APIJSONPointer.value(in: output, at: "/businessObservation/state")
            if outcome == .delayed {
                #expect(state == "unknown")
                #expect(try !store.load(plan: plan).businessReadbackVerified)
                let observe = ["api", "run", "observe"] + selection
                #expect(try await !invoke(observe, key: "SYNTHKEY02").ok)
                let observed = try await invoke(observe)
                let recheck = try #require(observed.data)
                #expect(try APIJSONPointer.value(in: recheck, at: "/businessObservation/state") == "matched")
            } else {
                #expect(state == "matched")
            }
            #expect(try store.load(plan: plan).businessReadbackVerified)
            #expect(wire.requests.count == (outcome == .delayed ? 3 : 2))
            #expect(wire.requests.dropFirst().allSatisfy { $0.method == "GET" && $0.path == "/v1/subscriptions/sub-1/prices" })
        }
        let requests = wire.requests
        #expect(try await !invoke(apply).ok)
        #expect(wire.requests == requests)
    }
}
