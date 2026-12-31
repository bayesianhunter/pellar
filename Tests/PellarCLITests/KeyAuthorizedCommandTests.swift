import Foundation
import PellarASC
import PellarCLI
import PellarCore
import Testing

@Suite("Key-authorized ASC operations", .enabled(if: ProcessInfo.processInfo.environment["PELLAR_OPENAPI_SPEC_PATH"] != nil,
    "Requires the pinned external Apple schema"))
struct KeyAuthorizedCommandTests {
    enum Outcome: Sendable { case writeDenied, readDenied, wrongResource }

    @Test("Device registration distinguishes a denied write from an unverified receipt and recovers by ID",
          arguments: [Outcome.writeDenied, .readDenied, .wrongResource])
    func registerDevice(_ outcome: Outcome) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let attributes: [String: JSONValue] = ["name": "Test phone", "platform": "IOS", "udid": "synthetic-device"]
        let input = APIOperationInput(operationID: "devices_createInstance", body: ["data": ["type": "devices", "attributes": .object(attributes)]])
        let privateValue = "synthetic-private-response"
        func device(_ id: String, status: Int = 200) throws -> ASCResponse {
            var fields = attributes
            fields["model"] = .string(privateValue)
            let body: JSONValue = ["data": ["type": "devices", "id": .string(id), "attributes": .object(fields)]]
            return .init(statusCode: status, body: try CanonicalJSON.data(for: body))
        }
        let error: JSONValue = ["errors": [["status": "403", "code": "FORBIDDEN_ERROR", "detail": .string(privateValue)]]]
        let denied = ASCResponse(statusCode: 403, body: try CanonicalJSON.data(for: error))
        let wire: ScriptedTransport
        if outcome == .writeDenied {
            wire = ScriptedTransport([denied])
        } else {
            let mismatch = try device("different")
            wire = ScriptedTransport([try device("registered", status: 201), outcome == .readDenied ? denied : mismatch, try device("registered")])
        }
        func invoke(_ args: [String], key: String = "SYNTHKEY01") async throws -> Envelope {
            let out = OutputLines(), err = OutputLines()
            let environment = ["HOME": root.path, "ASC_ISSUER_ID": "synthetic-issuer", "ASC_KEY_ID": key, "ASC_PRIVATE_KEY_PATH": "/never-read.p8"]
            _ = await ASCOverrides.$environment.withValue(environment) {
                await ASCOverrides.$transport.withValue(wire) {
                    await CLIRunner.run(root: PellarCommand.self, toolName: "pellar", arguments: args + ["--json", "--non-interactive"],
                        channels: .init(out: out.append, err: err.append))
                }
            }
            #expect(!out.text.contains(privateValue) && !err.text.contains(privateValue))
            return try out.envelope()
        }

        let request = root.appendingPathComponent("input.json"), planURL = root.appendingPathComponent("plan.json")
        let journal = root.appendingPathComponent("journal.jsonl"), grantURL = root.appendingPathComponent("grant.json")
        let selection = ["--plan", planURL.path, "--journal", journal.path]
        try SecureLocalFile.writePrivate(CanonicalJSON.data(for: input), to: request.path)
        let planned = try await invoke(["api", "plan", "create", "--input", request.path, "--output", planURL.path])
        try #require(planned.ok)
        let preview = try await invoke(["api", "plan", "show", "--plan", planURL.path])
        let data = try #require(preview.data)
        #expect(try APIJSONPointer.value(in: data, at: "/executionRoute/kind") == "exact_plan")
        #expect(try APIJSONPointer.value(in: data, at: "/plan/draft/input/body") == input.body)
        let started = try await invoke(["api", "run", "start"] + selection)
        try #require(started.ok)
        let builder = try OfficialAPICatalog.bundled().requestBuilder()
        let plan = try APIMutationFiles.readPlan(at: planURL, builder: builder)
        let store = APIMutationJournalStore(url: journal, builder: builder)
        let runID = try store.load(plan: plan).runID
        let now = Date(), formatter = ISO8601DateFormatter()
        let grant = APIMutationAuthorization(planHash: plan.planHash, runID: runID, authorizationID: "device-grant",
            confirmationText: "Register this synthetic test phone", authorizedAt: formatter.string(from: now.addingTimeInterval(-5)),
            expiresAt: formatter.string(from: now.addingTimeInterval(600)))
        try APIMutationFiles.writeAuthorization(grant, plan: plan, runID: runID, at: now, to: grantURL)
        let apply = ["api", "run", "apply", "--authorization", grantURL.path] + selection
        #expect(try await !invoke(apply, key: "SYNTHKEY02").ok)
        #expect(wire.requests.isEmpty)
        let result = try await invoke(apply)
        let receipt = try store.load(plan: plan)
        #expect(receipt.events[0].evidence["schema_version"] == "pellar/api-mutations/1.2.0")
        #expect(!receipt.businessReadbackVerified)
        let sent = try #require(wire.requests.first)
        #expect(sent.method == "POST" && sent.path == "/v1/devices")
        if outcome == .writeDenied {
            #expect(result.error?.code == "authorization_error")
            let details = try #require(result.error?.details)
            #expect(try APIJSONPointer.value(in: details, at: "/httpStatus") == 403)
            #expect(try APIJSONPointer.value(in: details, at: "/nextAction/kind") == "blocked")
            #expect(receipt.status == "http_rejected" && receipt.createdResourceID == nil)
            #expect(try await !invoke(["api", "run", "observe"] + selection).ok)
            #expect(wire.requests.count == 1)
        } else {
            let pending = try #require(result.data)
            #expect(receipt.status == "http_succeeded" && receipt.createdResourceID == "registered")
            #expect(try APIJSONPointer.value(in: pending, at: "/httpStatus") == 201)
            #expect(try APIJSONPointer.value(in: pending, at: "/createdResourceID") == "registered")
            #expect(try APIJSONPointer.value(in: pending, at: "/businessObservation/state") == "unknown")
            if outcome == .readDenied {
                #expect(try APIJSONPointer.value(in: pending, at: "/businessObservation/httpStatus") == 403)
                #expect(try APIJSONPointer.value(in: pending, at: "/nextAction/kind") == "blocked")
            }
            let observe = ["api", "run", "observe"] + selection
            #expect(try await !invoke(observe, key: "SYNTHKEY02").ok)
            let observed = try await invoke(observe)
            let verified = try #require(observed.data)
            #expect(try APIJSONPointer.value(in: verified, at: "/businessObservation/state") == "matched")
            #expect(try APIJSONPointer.value(in: verified, at: "/businessObservation/resourceID") == "registered")
            #expect(try store.load(plan: plan).businessReadbackVerified)
            #expect(wire.requests.map(\.method) == ["POST", "GET", "GET"])
            #expect(wire.requests.dropFirst().allSatisfy { $0.path == "/v1/devices/registered" })
        }
        let requests = wire.requests
        #expect(try await !invoke(apply).ok)
        #expect(wire.requests == requests)
        #expect(try !String(contentsOf: journal, encoding: .utf8).contains(privateValue))
    }
}
