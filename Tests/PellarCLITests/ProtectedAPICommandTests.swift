import PellarASC
import PellarCLI
import PellarCore
import Foundation
import Testing

private enum Enrollment: Equatable, Sendable {
    case matched, pending, offline, conflict, readFailure(Int)
    case existing, enrolled, wrongApp, teamDenied, lookupOffline(String), lookupUnavailable
    case lost, refused(Int)
}

private actor ProtectedCLIWire: ASCTransporting {
    var requests: [ASCRequest] = []
    private var enrollment = Enrollment.matched
    private var invited = false
    private var assigned = false
    func simulate(_ result: Enrollment) { enrollment = result }
    let existing: Bool
    init(existing: Bool = false) { self.existing = existing }
    func send(_ request: ASCRequest) throws -> ASCResponse {
        requests.append(request)
        if request.method == "POST", request.path == "/v1/builds/build-1/relationships/betaGroups" {
            assigned = true
            return .init(statusCode: 204)
        }
        if request.method == "POST", request.path == "/v1/betaTesters" {
            if case .refused(let status) = enrollment { return .init(statusCode: status) }
            invited = true
            if enrollment == .lost { throw URLError(.networkConnectionLost) }
            return .init(statusCode: 201, body: Data(#"{"data":{"type":"betaTesters"}}"#.utf8))
        }
        guard request.method == "GET" else { throw OpsError(code: .internalError, message: "Preparation attempted a write.") }
        if case .lookupOffline(let path) = enrollment, request.path == path {
            let target = try URLSessionASCTransport.makeURLRequest(for: request, configuration: .init(), token: "synthetic")
            let url = try #require(target.url?.absoluteString)
            throw OpsError(code: .transportError, message: "Offline \(url)",
                details: ["url": .string(url), "urlErrorCode": .int(URLError.notConnectedToInternet.rawValue)])
        }
        let document: JSONValue
        switch request.path {
        case "/v1/apps/123": document = ["data": ["type": "apps", "id": "123", "attributes": ["bundleId": "com.example.synthetic"]]]
        case "/v1/betaGroups/manual":
            document = ["data": ["type": "betaGroups", "id": "manual", "attributes": ["isInternalGroup": true, "hasAccessToAllBuilds": false],
                "relationships": ["app": ["data": ["type": "apps", "id": "123"]]]]]
        case "/v1/builds/build-1":
            document = ["data": ["type": "builds", "id": "build-1",
                "attributes": ["processingState": "VALID", "expired": false, "buildAudienceType": "INTERNAL_ONLY"],
                "relationships": ["app": ["data": ["type": "apps", "id": "123"]]]]]
        case "/v1/builds/build-1/buildBetaDetail":
            document = ["data": ["type": "buildBetaDetails", "id": "detail", "attributes": ["internalBuildState": "IN_BETA_TESTING"]]]
        case "/v1/builds":
            if assigned, case .readFailure(let status) = enrollment {
                return .init(statusCode: status, headers: ["retry-after": "120"])
            }
            document = ["data": assigned ? [["type": "builds", "id": "build-1"]] : [],
                        "meta": ["paging": ["total": assigned ? 1 : 0]]]
        case "/v1/betaGroups/group-1":
            document = ["data": ["type": "betaGroups", "id": "group-1", "attributes": ["isInternalGroup": true, "hasAccessToAllBuilds": true],
                "relationships": ["app": ["data": ["type": "apps", "id": "123"]]]]]
        case "/v1/betaGroups/group-1/builds": document = ["data": []]
        case "/v1/users":
            if enrollment == .teamDenied { return .init(statusCode: 403) }
            document = ["data": [["type": "users", "id": "user-1", "attributes": ["username": "synthetic@example.invalid", "roles": ["ADMIN"], "allAppsVisible": true]]]]
        case "/v1/betaTesters/tester-1/apps":
            document = ["data": [["type": "apps", "id": enrollment == .wrongApp ? "456" : "123"]]]
        case "/v1/betaTesters", "/v1/betaGroups/group-1/betaTesters":
            if enrollment == .lookupUnavailable { return .init(statusCode: 503) }
            let roster = request.path != "/v1/betaTesters"
            if invited && roster {
                if case .readFailure(let status) = enrollment {
                    return .init(statusCode: status, body: Data(#"{"errors":[{"detail":"private@example.invalid"}]}"#.utf8))
                }
                if enrollment == .offline {
                    throw OpsError(code: .transportError, message: "Offline: private@example.invalid",
                        details: ["urlErrorCode": .int(URLError.notConnectedToInternet.rawValue)])
                }
            }
            let exists = invited || [Enrollment.existing, .enrolled, .wrongApp].contains(enrollment)
            let member = enrollment == .enrolled || (invited && enrollment != .pending)
            let tester: JSONValue = ["type": "betaTesters", "id": roster && enrollment == .conflict ? "tester-2" : "tester-1",
                "attributes": ["email": "synthetic@example.invalid"]]
            document = ["data": (roster ? member : exists) ? [tester] : []]
        case "/v1/apps/123/appStoreVersions":
            document = ["data": existing ? [["type": "appStoreVersions", "id": "draft-1", "attributes": ["versionString": "1.9.3", "platform": "IOS", "appVersionState": "PREPARE_FOR_SUBMISSION"]]] : []]
        case "/v2/appStoreVersionExperiments/experiment-1": document = ["data": ["type": "appStoreVersionExperiments", "id": "experiment-1", "attributes": ["state": "PREPARE_FOR_SUBMISSION"], "relationships": ["app": ["data": ["type": "apps", "id": "123"]]]]]
        case "/v2/appStoreVersionExperiments/experiment-1/appStoreVersionExperimentTreatments": document = ["data": []]
        default: throw OpsError(code: .internalError, message: "Unexpected synthetic read.")
        }
        return .init(statusCode: 200, headers: ["content-type": "application/json"], body: try CanonicalJSON.data(for: document))
    }

    nonisolated func invoke(_ arguments: [String], stderr: OutputLines = OutputLines()) async throws -> Envelope {
        let lines = OutputLines()
        let environment = ["HOME": "/nonexistent", "PELLAR_RECORDS_DIRECTORY": "/nonexistent/records",
            "ASC_ISSUER_ID": "synthetic-issuer", "ASC_KEY_ID": "SYNTHKEY01", "ASC_PRIVATE_KEY_PATH": "/never-read.p8"]
        _ = await ASCOverrides.$environment.withValue(environment) {
            await ASCOverrides.$transport.withValue(self) {
                await CLIRunner.run(root: PellarCommand.self, toolName: "pellar", arguments: arguments + ["--json", "--non-interactive"],
                    channels: .init(out: lines.append, err: stderr.append))
            }
        }
        return try lines.envelope()
    }
}

@Suite("Protected API CLI preparation uses current policy without creating consent", .enabled(if: ProcessInfo.processInfo.environment["PELLAR_OPENAPI_SPEC_PATH"] != nil, "Requires the pinned external Apple schema"))
struct ProtectedAPICommandTests {
    private func writeRegistry(_ registry: URL, hold: Bool = false) throws {
        try FileManager.default.createDirectory(at: registry, withIntermediateDirectories: true)
        let descriptor: JSONValue = ["schemaVersion": "pellar/1.0.0", "id": "synthetic", "repository": ["host": "github.com", "path": "example/synthetic"],
            "xcode": ["kind": "project", "path": "Synthetic.xcodeproj", "scheme": "Synthetic", "configuration": "Release"],
            "expectedBundleIdentifier": "com.example.synthetic", "expectedTeamID": "SYNTHETIC1", "sourcePolicy": "AGENTS.md", "releaseEnabled": .bool(!hold), "ascAppID": "123"]
        try CanonicalJSON.data(for: descriptor).write(to: registry.appendingPathComponent("synthetic.json"))
    }

    private func startInvitation(_ wire: ProtectedCLIWire, in root: URL) async throws
        -> (plan: APIMutationPlan, store: APIMutationJournalStore, selection: [String], apply: [String]) {
        let registry = root.appendingPathComponent("registry"), request = root.appendingPathComponent("request.json")
        let planURL = root.appendingPathComponent("plan.json"), journalURL = root.appendingPathComponent("journal.jsonl")
        try writeRegistry(registry)
        let guide = try await wire.invoke(["guide", "--topic", "api"])
        guard case .object(let content)? = guide.data, case .array(let steps)? = content["steps"] else {
            throw OpsError(code: .internalError, message: "Missing API guide")
        }
        let strings = steps.compactMap { if case .string(let text) = $0 { text } else { nil as String? } }
        #expect(strings.contains { $0.contains("filter[apps]") && $0.contains("filter[email]") })
        let example = try #require(strings.first { $0.contains("\"betaTesters_createInstance\"") })
        let json = try #require(example.firstMatch(of: /\{.*\}/)?.output)
        try SecureLocalFile.writePrivate(Data(json.utf8), to: request.path)
        let command = try #require(example.firstMatch(of: /api plan prepare --project \S+ --input \S+\.json/)?.output)
        let prepare = command.split(separator: " ").map { argument in
            switch argument {
            case "PROJECT_ID": "synthetic"
            case "/absolute/private/request.json": request.path
            default: String(argument)
            }
        }
        let registryArgs = ["--registry-directory", registry.path]
        let prepared = try await wire.invoke(prepare + ["--output", planURL.path] + registryArgs)
        try #require(prepared.ok)
        #expect(!EnvelopeEncoding.encode(prepared).contains("@"))
        let preview = try await wire.invoke(["api", "plan", "show", "--plan", planURL.path])
        guard case .object(let data)? = preview.data else { throw OpsError(code: .internalError, message: "Missing private preview") }
        #expect(data["requiresDirectConfirmation"] == true && EnvelopeEncoding.encode(preview).contains("synthetic@example.invalid"))
        let selection = ["--plan", planURL.path, "--journal", journalURL.path] + registryArgs
        let started = try await wire.invoke(["api", "run", "start"] + selection)
        try #require(started.ok)
        #expect(await wire.requests.allSatisfy { $0.method == "GET" })
        let builder = try OfficialAPICatalog.bundled().requestBuilder()
        let plan = try APIMutationFiles.readPlan(at: planURL, builder: builder)
        let store = APIMutationJournalStore(url: journalURL, builder: builder)
        let runID = try store.load(plan: plan).runID
        let grantURL = root.appendingPathComponent("grant.json"), now = Date(), formatter = ISO8601DateFormatter()
        let grant = APIMutationAuthorization(planHash: plan.planHash, runID: runID, authorizationID: "invite", confirmationText: "Invite this synthetic team user",
            authorizedAt: formatter.string(from: now.addingTimeInterval(-1)), expiresAt: formatter.string(from: now.addingTimeInterval(600)))
        try APIMutationFiles.writeAuthorization(grant, plan: plan, runID: runID, at: now, to: grantURL)
        return (plan, store, selection, ["api", "run", "apply", "--authorization", grantURL.path] + selection)
    }

    @Test("Build assignment readback stops at access and throttle errors without repeating the assignment",
          arguments: [401, 403, 429])
    func assignmentRefusal(_ status: Int) async throws {
        let wire = ProtectedCLIWire(), root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try writeRegistry(root)
        let request = root.appendingPathComponent("request.json"), planURL = root.appendingPathComponent("plan.json")
        let journal = root.appendingPathComponent("journal.jsonl"), grantURL = root.appendingPathComponent("grant.json")
        let input = APIOperationInput(operationID: "builds_betaGroups_createToManyRelationship", path: ["id": "build-1"],
            body: ["data": [["type": "betaGroups", "id": "manual"]]])
        try SecureLocalFile.writePrivate(CanonicalJSON.data(for: input), to: request.path)
        let context = ["--registry-directory", root.path]
        try #require(try await wire.invoke(["api", "plan", "prepare", "--project", "synthetic", "--input", request.path,
                                          "--output", planURL.path] + context).ok)
        let selection = ["--plan", planURL.path, "--journal", journal.path] + context
        try #require(try await wire.invoke(["api", "run", "start"] + selection).ok)
        let builder = try OfficialAPICatalog.bundled().requestBuilder()
        let plan = try APIMutationFiles.readPlan(at: planURL, builder: builder)
        let store = APIMutationJournalStore(url: journal, builder: builder)
        let runID = try store.load(plan: plan).runID
        let now = Date(), formatter = ISO8601DateFormatter()
        let grant = APIMutationAuthorization(planHash: plan.planHash, runID: runID, authorizationID: "assign",
            confirmationText: "Assign the synthetic build to one manual group", authorizedAt: formatter.string(from: now.addingTimeInterval(-1)),
            expiresAt: formatter.string(from: now.addingTimeInterval(600)))
        try APIMutationFiles.writeAuthorization(grant, plan: plan, runID: runID, at: now, to: grantURL)
        await wire.simulate(.readFailure(status))
        let apply = ["api", "run", "apply", "--authorization", grantURL.path] + selection
        let result = try await wire.invoke(apply)
        let data = try #require(result.data)
        #expect(try APIJSONPointer.value(in: data, at: "/status") == "http_succeeded")
        #expect(try APIJSONPointer.value(in: data, at: "/businessObservation/httpStatus") == .int(status))
        #expect(try APIJSONPointer.value(in: data, at: "/nextAction/kind") == "blocked")
        if status == 429 { #expect(try APIJSONPointer.value(in: data, at: "/businessObservation/retryAfterSeconds") == 120) }
        #expect(try !store.load(plan: plan).businessReadbackVerified)
        #expect(try await !wire.invoke(apply).ok)
        await wire.simulate(.matched)
        #expect(try await wire.invoke(["api", "run", "observe"] + selection).ok)
        #expect(try store.load(plan: plan).businessReadbackVerified)
        #expect(await wire.requests.filter { $0.method != "GET" }.count == 1)
    }

    @Test("the guide invitation requires protected preparation and verifies membership without a response ID")
    func firstInvitation() async throws {
        let wire = ProtectedCLIWire(), root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (plan, store, selection, apply) = try await startInvitation(wire, in: root)
        let raw = root.appendingPathComponent("raw.json"), input = root.appendingPathComponent("request.json")
        #expect(try await wire.invoke(["api", "plan", "create", "--input", input.path, "--output", raw.path]).ok)
        #expect(try await !wire.invoke(["api", "run", "start", "--plan", raw.path, "--journal", root.appendingPathComponent("raw.jsonl").path]).ok)
        let result = try await wire.invoke(apply)
        guard case .object(let data)? = result.data, case .object(let facts)? = data["businessObservation"] else {
            Issue.record("Missing invitation readback"); return
        }
        #expect(result.ok && data["httpStatus"] == 201 && data["status"] == "http_succeeded" && data["nextAction"] == .null)
        #expect(facts["state"] == "matched" && facts["appID"] == "123" && facts["testerIDs"] == ["tester-1"])
        #expect(facts["creationAttributionVerified"] == false && facts["invitationDeliveryVerified"] == false)
        #expect(!EnvelopeEncoding.encode(result).contains("@"))
        let finished = try store.load(plan: plan)
        #expect(finished.businessReadbackVerified)
        await wire.simulate(.offline)
        let recheck = try await wire.invoke(["api", "run", "observe"] + selection)
        guard case .object(let output)? = recheck.data, case .object(let current)? = output["businessObservation"] else {
            Issue.record("Missing manual observation"); return
        }
        #expect(current["state"] == "unknown" && output["nextAction"] == .null)
        #expect(try store.load(plan: plan).head == finished.head)
        #expect(try !String(contentsOf: store.url, encoding: .utf8).contains("@"))
        #expect(try await !wire.invoke(apply).ok)
        let writes = await wire.requests.filter { $0.method != "GET" }
        #expect(writes.count == 1 && writes.first?.path == "/v1/betaTesters")
        let body = try #require(writes.first?.body)
        #expect(try JSONDecoder().decode(JSONValue.self, from: body) == plan.draft.input.body)
    }

    @Test("an offline identity lookup keeps the invitation address out of prepare and apply diagnostics",
          arguments: ["/v1/users", "/v1/betaTesters"])
    func invitationLookupPrivacy(_ path: String) async throws {
        let wire = ProtectedCLIWire(), root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (plan, store, _, apply) = try await startInvitation(wire, in: root)
        let pending = try store.load(plan: plan)
        await wire.simulate(.lookupOffline(path))
        let prepare = ["api", "plan", "prepare", "--project", "synthetic", "--input", root.appendingPathComponent("request.json").path,
            "--registry-directory", root.appendingPathComponent("registry").path]
        for arguments in [prepare, apply] {
            let stderr = OutputLines()
            let result = try await wire.invoke(arguments, stderr: stderr)
            #expect(result.error?.code == "transport_error")
            #expect(result.error?.message.lowercased().contains("network") == true)
            let output = EnvelopeEncoding.encode(result) + stderr.text
            #expect(!output.contains("example.invalid") && !output.contains("api.appstoreconnect.apple.com"))
            guard case .object(let details)? = result.error?.details else { Issue.record("Missing network details"); return }
            #expect(details["urlErrorCode"] == .int(URLError.notConnectedToInternet.rawValue))
            if arguments == apply {
                guard case .object(let next)? = details["nextAction"] else { Issue.record("Missing recovery"); return }
                #expect(next["kind"] == "blocked" && next["command"] != nil)
            }
        }
        #expect(try store.load(plan: plan).head == pending.head)
        #expect(await wire.requests.allSatisfy { $0.method == "GET" })
    }

    @Test("a changed or inaccessible enrollment target stops before intent and offers cancellation",
          arguments: [Enrollment.existing, .enrolled, .wrongApp, .teamDenied, .lookupUnavailable])
    fileprivate func invitationPreflight(_ scenario: Enrollment) async throws {
        let wire = ProtectedCLIWire(), root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (plan, store, selection, apply) = try await startInvitation(wire, in: root)
        let pending = try store.load(plan: plan)
        await wire.simulate(scenario)
        let result = try await wire.invoke(apply)
        guard case .object(let details)? = result.error?.details, case .object(let next)? = details["nextAction"],
              case .string(let reason)? = next["reason"], case .array(let command)? = next["command"] else {
            Issue.record("Missing preflight recovery"); return
        }
        #expect(next["kind"] == "blocked" && reason.contains("api run apply") && reason.lowercased().contains("cancel"))
        #expect(reason.contains("No invitation was sent"))
        #expect(argv(command) == ["api", "run", "cancel"] + selection)
        if scenario == .teamDenied {
            #expect(details["httpStatus"] == 403 && details["operationID"] != .string(plan.draft.input.operationID))
            #expect(result.error?.message.contains("users_getCollection") == true)
        } else if scenario == .lookupUnavailable {
            #expect(details["httpStatus"] == 503 && reason.contains("HTTP 503"))
        } else if scenario == .wrongApp {
            #expect(details["existingTesterID"] == nil)
            #expect(await wire.requests.contains { $0.path == "/v1/betaTesters/tester-1/apps" })
        } else {
            #expect(details["existingTesterID"] == "tester-1" && details["alreadyEnrolled"] == .bool(scenario == .enrolled))
            if scenario == .enrolled { #expect(reason.contains("tester-1") && reason.contains("group-1")) }
        }
        #expect(!EnvelopeEncoding.encode(result).contains("@"))
        #expect(try store.load(plan: plan).head == pending.head)
        #expect(try await wire.invoke(argv(command)).ok)
        #expect(try store.load(plan: plan).status == "cancelled")
        #expect(await wire.requests.allSatisfy { $0.method == "GET" })
    }

    @Test("a refused or lost invitation cannot be sent again, even if observation finds the tester",
          arguments: [Enrollment.refused(403), .refused(409), .lost])
    fileprivate func failedInvitation(_ scenario: Enrollment) async throws {
        let wire = ProtectedCLIWire(), root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (plan, store, selection, apply) = try await startInvitation(wire, in: root)
        await wire.simulate(scenario)
        let result = try await wire.invoke(apply)
        #expect(!result.ok)
        let journal = try store.load(plan: plan)
        let reads = await wire.requests.count
        let status = try await wire.invoke(["api", "run", "status"] + selection)
        #expect(await wire.requests.count == reads)
        guard case .object(let data)? = status.data, case .object(let next)? = data["nextAction"] else {
            Issue.record("Missing dispatch outcome"); return
        }
        #expect(data["automaticReplayAllowed"] == false && data["journalHead"] == .string(journal.head))
        if case .refused(let code) = scenario {
            #expect(data["status"] == "http_rejected" && data["httpStatus"] == .int(code))
            #expect(next["kind"] == "blocked" && next["command"] == nil)
        } else {
            guard case .array(let command)? = next["command"] else { Issue.record("Missing read-only observation"); return }
            #expect(argv(command) == ["api", "run", "observe"] + selection)
            let observed = try await wire.invoke(argv(command))
            guard case .object(let output)? = observed.data, case .object(let facts)? = output["businessObservation"],
                  case .object(let stop)? = output["nextAction"] else { Issue.record("Missing observation outcome"); return }
            #expect(output["status"] == "unknown" && facts["state"] == "matched" && facts["creationAttributionVerified"] == false)
            #expect(stop["kind"] == "blocked" && stop["command"] == nil)
            guard case .string(let reason)? = stop["reason"] else { Issue.record("Missing stop reason"); return }
            #expect(reason.lowercased().contains("stop observing"))
        }
        #expect(try await !wire.invoke(apply).ok)
        #expect(try await !wire.invoke(["api", "run", "cancel"] + selection).ok)
        #expect(try store.load(plan: plan).head == journal.head)
        #expect(await wire.requests.filter { $0.method != "GET" }.count == 1)
    }

    @Test("an unverified invitation pauses until a manual observation can confirm the original run",
          arguments: [Enrollment.pending, .conflict, .offline, .readFailure(401), .readFailure(403), .readFailure(404), .readFailure(429)])
    fileprivate func invitationReadback(_ scenario: Enrollment) async throws {
        let wire = ProtectedCLIWire(), root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (plan, store, selection, apply) = try await startInvitation(wire, in: root)
        await wire.simulate(scenario)
        let result = try await wire.invoke(apply)
        let receipt = try store.load(plan: plan)
        #expect(receipt.status == "http_succeeded" && !receipt.businessReadbackVerified)
        var response = result
        for attempt in 1...2 {
            guard case .object(let data)? = response.data, case .object(let facts)? = data["businessObservation"],
                  case .string(let failure)? = facts["reason"],
                  case .object(let next)? = data["nextAction"], case .string(let reason)? = next["reason"],
                  case .array(let command)? = next["command"] else { Issue.record("Missing readback recovery"); return }
            #expect(response.ok && data["status"] == "http_succeeded" && data["journalHead"] == .string(receipt.head))
            #expect(facts["state"] == "unknown" && next["kind"] == "blocked" && reason.contains(failure))
            #expect(argv(command) == ["api", "run", "observe"] + selection)
            #expect(!EnvelopeEncoding.encode(response).contains("@"))
            if case .readFailure(let code) = scenario { #expect(reason.contains("HTTP \(code)")) }
            if scenario == .offline { #expect(reason.lowercased().contains("network")) }
            #expect(try store.load(plan: plan).head == receipt.head)
            if attempt == 2 {
                #expect(try await !wire.invoke(apply).ok)
                await wire.simulate(.matched)
            }
            response = try await wire.invoke(argv(command))
        }
        guard case .object(let data)? = response.data, case .object(let facts)? = data["businessObservation"] else {
            Issue.record("Missing resolved membership"); return
        }
        #expect(response.ok && facts["state"] == "matched" && data["nextAction"] == .null)
        #expect(try store.load(plan: plan).businessReadbackVerified)
        #expect(await wire.requests.filter { $0.method != "GET" }.count == 1)
    }

    @Test("preparation uses no build or private key, identifies existing drafts and refuses registry holds", arguments: ["protected", "draft", "existing", "hold"])
    func prepare(_ scenario: String) async throws {
        let hold = scenario == "hold"
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString), registry = root.appendingPathComponent("registry")
        defer { try? FileManager.default.removeItem(at: root) }
        try writeRegistry(registry, hold: hold)
        let inputURL = root.appendingPathComponent("input.json"), output = root.appendingPathComponent("plan.json")
        let input = APIOperationInput(operationID: ProtectedAPIAction.deleteUnstartedExperiment.operationID, path: ["id": "experiment-1"])
        try SecureLocalFile.writePrivate(CanonicalJSON.data(for: input), to: inputURL.path)
        let wire = ProtectedCLIWire(existing: scenario == "existing"), lines = OutputLines()
        let args = scenario == "protected"
            ? ["api", "plan", "prepare", "--project", "synthetic", "--input", inputURL.path, "--output", output.path, "--registry-directory", registry.path, "--json", "--non-interactive"]
            : ["app-store-versions", "prepare-draft", "--project", "synthetic", "--marketing-version", "1.9.3", "--output", output.path, "--registry-directory", registry.path, "--json", "--non-interactive"]
        let exit = await ASCOverrides.$environment.withValue(["HOME": "/nonexistent", "ASC_ISSUER_ID": "synthetic-issuer", "ASC_KEY_ID": "SYNTHKEY01", "ASC_PRIVATE_KEY_PATH": "/never-read.p8"]) {
            await ASCOverrides.$transport.withValue(wire) {
                await CLIRunner.run(root: PellarCommand.self, toolName: "pellar", arguments: args, channels: .init(out: lines.append, err: { _ in }))
            }
        }
        let envelope = try lines.envelope()
        #expect(envelope.command == (scenario == "protected" ? "pellar api plan prepare" : "pellar app-store-versions prepare-draft"))
        if hold {
            #expect(exit == 77 && !envelope.ok)
            #expect(await wire.requests.isEmpty)
            #expect(!FileManager.default.fileExists(atPath: output.path))
        } else if scenario == "existing" {
            #expect(exit == 0 && envelope.ok)
            #expect(!FileManager.default.fileExists(atPath: output.path))
            guard case .object(let data)? = envelope.data else { Issue.record("missing existing draft output"); return }
            #expect(data["disposition"] == "existing" && data["versionID"] == "draft-1" && data["remoteWrites"] == false)
            #expect(await wire.requests.allSatisfy { $0.method == "GET" })
        } else {
            #expect(exit == 0 && envelope.ok)
            let plan = try APIMutationFiles.readPlan(at: output, builder: OfficialAPICatalog.bundled().requestBuilder())
            guard case .protectedOperation(let context)? = plan.draft.policyContext else { Issue.record("missing fixed context"); return }
            #expect(context.appID == "123" && context.action == (scenario == "protected" ? .deleteUnstartedExperiment : .createDraftVersion))
            #expect(await wire.requests.allSatisfy { $0.method == "GET" })
            guard case .object(let data)? = envelope.data else { Issue.record("missing plan output"); return }
            #expect(data["remoteWrites"] == false && data["requiresDirectConfirmation"] == true)
        }
    }
}
