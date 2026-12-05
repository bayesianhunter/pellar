import Foundation
import PellarASC
import PellarCore
import PellarExecution
import Testing

actor IconWire: ASCTransporting {
    let scenario: String
    var icon = "Old"
    var writes = 0
    let appID: String
    init(_ scenario: String = "unknown", appID: String = "app-1") { self.scenario = scenario; self.appID = appID }
    func send(_ request: ASCRequest) throws -> ASCResponse {
        func rel(_ type: String, _ id: String) -> JSONValue { ["data": ["type": .string(type), "id": .string(id)]] }
        func row(_ type: String, _ id: String, _ attrs: [String: JSONValue] = [:], _ relationships: [String: JSONValue] = [:]) -> JSONValue {
            ["type": .string(type), "id": .string(id), "attributes": .object(attrs), "relationships": .object(relationships)]
        }
        if request.method != "GET" {
            writes += 1; icon = "Blue"
            if scenario == "lost" { throw URLError(.networkConnectionLost) }
            let document: JSONValue = ["data": row("appStoreVersionExperimentTreatments", "treatment-1", ["name": "Variant", "appIconName": .string(icon)],
                                                    ["appStoreVersionExperimentV2": rel("appStoreVersionExperiments", "experiment-1")])]
            return .init(statusCode: request.method == "POST" ? 201 : 200, body: try CanonicalJSON.data(for: document))
        }
        let document: JSONValue
        switch request.path {
        case "/v2/appStoreVersionExperiments/experiment-1":
            var relationships = ["app": rel("apps", scenario == "foreign" ? "app-2" : appID)]
            if ["available", "absent", "empty", "incomplete", "auth401", "auth403", "throttled"].contains(scenario) { relationships["latestControlVersion"] = rel("appStoreVersions", "live") }
            var attributes: [String: JSONValue] = ["platform": "IOS", "state": scenario == "review" ? "IN_REVIEW" : "PREPARE_FOR_SUBMISSION"]
            if scenario == "running" { attributes["startDate"] = "2026-11-16T00:00:00Z" }
            document = ["data": row("appStoreVersionExperiments", "experiment-1", attributes, relationships)]
        case "/v1/appStoreVersionExperimentTreatments/treatment-1":
            document = ["data": row("appStoreVersionExperimentTreatments", "treatment-1", ["appIconName": scenario == "drift" ? "Changed" : .string(icon), "name": "Variant"],
                                    ["appStoreVersionExperimentV2": rel("appStoreVersionExperiments", "experiment-1")])]
        case "/v2/appStoreVersionExperiments/experiment-1/appStoreVersionExperimentTreatments": document = ["data": []]
        case "/v1/appStoreVersions/live":
            document = ["data": row("appStoreVersions", "live", ["appVersionState": "READY_FOR_DISTRIBUTION"], ["app": rel("apps", appID)])]
        case "/v1/appStoreVersions/live/build":
            document = ["data": row("builds", "build-1", ["processingState": "VALID"], ["app": rel("apps", appID)])]
        case "/v1/builds/build-1/icons":
            let refusal = ["auth401": 401, "auth403": 403, "throttled": 429]
            if let status = refusal[scenario] { return .init(statusCode: status, body: Data(#"{"errors":[{"status":"\#(status)"}]}"#.utf8)) }
            if scenario == "empty" { document = ["data": []] }
            else if scenario == "incomplete" { document = ["data": [], "meta": ["paging": ["total": 2]]] }
            else { document = ["data": [row("buildIcons", "icon-1", ["iconType": "ALTERNATE_EXPERIMENT", "name": scenario == "absent" ? "Other" : "Blue"])]] }
        default: throw OpsError(code: .configurationError, message: "Unexpected icon fixture read " + request.path)
        }
        return .init(statusCode: 200, body: try CanonicalJSON.data(for: document))
    }
}

@Suite("Native experiment icon execution and unknown recovery")
struct PPOIconExecutionTests {
    private let now = Date(timeIntervalSince1970: 1_795_000_000)
    private let identity = APICredentialIdentity.individual(keyID: "synthetic")
    private func fixture(create: Bool = false) throws -> ProductPagePlan {
        try .create(.init(createdAt: ISO8601DateFormatter().string(from: now), appID: "app-1", operations: [
            .init(id: "icon", action: create ? .createTreatment : .setTreatmentIcon, name: create ? "Variant" : nil,
                  experiment: .init(id: "experiment-1"), treatment: create ? nil : .init(id: "treatment-1"),
                  icon: .init(name: "Blue", baselineName: create ? nil : "Old", identity: identity))]))
    }
    private func grant(_ plan: ProductPagePlan, _ journal: ProductPageJournal) throws -> ProductPageAuthorization {
        let action = plan.draft.operations[0].action
        return .init(planHash: plan.planHash, runID: journal.runID, entries: [
            .init(authorizationID: "confirmed", action: action, confirmationText: "Select Blue only for this exact treatment",
                  authorizedAt: ISO8601DateFormatter().string(from: now), expiresAt: ISO8601DateFormatter().string(from: now.addingTimeInterval(3600)),
                  scopeSHA256: try ProductPageAuthorization.scope(plan: plan, action: action))])
    }
    @Test("unavailable or incomplete binary evidence does not invent a universal blocking gate", arguments: ["unknown", "empty", "incomplete", "available"])
    func success(_ scenario: String) async throws {
        let wire = IconWire(scenario), plan = try fixture()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try AssetLibraryFiles.prepareDirectory(directory)
        let store = ProductPageJournalStore(url: directory.appendingPathComponent("run.json")), initial = try store.start(plan: plan, at: now)
        let result = try await ProductPageExecution(client: ASCClient(transport: wire), now: { now }, sleep: {}, identity: identity)
            .execute(plan: plan, store: store, authorization: grant(plan, initial), observeOnly: false)
        #expect(result.finished)
        #expect(await wire.writes == 1)
        let rawCheck = result.events.first(where: { $0.kind == .completed })?.evidence["icon_binary_check"]
        guard case .object(let check)? = rawCheck else { Issue.record("Missing icon binary check"); return }
        #expect(check["status"] == .string(scenario == "available" ? "observed_in_published_build" : "notValidated"))
    }
    @Test("explicit absence, state, ownership or baseline conflicts cause zero writes", arguments: ["absent", "review", "running", "foreign", "drift"])
    func blocked(_ scenario: String) async throws {
        let wire = IconWire(scenario), plan = try fixture()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try AssetLibraryFiles.prepareDirectory(directory)
        let store = ProductPageJournalStore(url: directory.appendingPathComponent("run.json")), initial = try store.start(plan: plan, at: now)
        let execution = ProductPageExecution(client: ASCClient(transport: wire), now: { now }, sleep: {}, identity: identity)
        await #expect(throws: OpsError.self) { _ = try await execution.execute(plan: plan, store: store, authorization: grant(plan, initial), observeOnly: false) }
        #expect(await wire.writes == 0)
    }
    @Test("a refused credential during the published-binary probe stops before the write; other probe failures stay notValidated", arguments: [
        ("auth401", true), ("auth403", true), ("throttled", false)])
    func probeRefusal(_ scenario: String, _ stops: Bool) async throws {
        let wire = IconWire(scenario), plan = try fixture()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try AssetLibraryFiles.prepareDirectory(directory)
        let store = ProductPageJournalStore(url: directory.appendingPathComponent("run.json")), initial = try store.start(plan: plan, at: now)
        let execution = ProductPageExecution(client: ASCClient(transport: wire), now: { now }, sleep: {}, identity: identity)
        if stops {
            await #expect(throws: OpsError.self) { _ = try await execution.execute(plan: plan, store: store, authorization: grant(plan, initial), observeOnly: false) }
            #expect(try store.load(plan: plan).head == initial.head)
            #expect(await wire.writes == 0)
        } else {
            let result = try await execution.execute(plan: plan, store: store, authorization: grant(plan, initial), observeOnly: false)
            guard case .object(let check)? = result.events.first(where: { $0.kind == .completed })?.evidence["icon_binary_check"] else { Issue.record("Missing check"); return }
            #expect(check["status"] == "notValidated" && check["probeErrorCode"] == "rate_limited")
            #expect(await wire.writes == 1)
        }
    }
    @Test("a cancelled probe or run stops before the intent, as the URL session transport reports it", arguments: ["wrapped", "cancelled-after-probe"])
    func cancelledProbe(_ mode: String) async throws {
        let wire = IconWire("available"), plan = try fixture()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try AssetLibraryFiles.prepareDirectory(directory)
        let store = ProductPageJournalStore(url: directory.appendingPathComponent("run.json")), initial = try store.start(plan: plan, at: now)
        let execution = ProductPageExecution(client: ASCClient(transport: CancellingWire(base: wire, cancelTask: mode != "wrapped")), now: { now }, sleep: {}, identity: identity)
        let authorization = try grant(plan, initial)
        let task = Task { try await execution.execute(plan: plan, store: store, authorization: authorization, observeOnly: false) }
        do {
            _ = try await task.value
            Issue.record("A cancelled probe must stop the run")
        } catch let error as OpsError {
            #expect(mode == "wrapped" && error.code == .transportError && error.details?["urlErrorCode"] == .int(-999))
        } catch {
            #expect(mode != "wrapped" && error is CancellationError)
        }
        #expect(try store.load(plan: plan).head == initial.head)
        #expect(await wire.writes == 0)
    }
    @Test("a known PATCH identity reconciles a lost response without another write")
    func reconcile() async throws {
        let wire = IconWire("lost"), plan = try fixture()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try AssetLibraryFiles.prepareDirectory(directory)
        let store = ProductPageJournalStore(url: directory.appendingPathComponent("run.json")), initial = try store.start(plan: plan, at: now)
        let execution = ProductPageExecution(client: ASCClient(transport: wire), now: { now }, sleep: {}, identity: identity)
        await #expect(throws: OpsError.self) { _ = try await execution.execute(plan: plan, store: store, authorization: grant(plan, initial), observeOnly: false) }
        let result = try await execution.execute(plan: plan, store: store, authorization: nil, observeOnly: true)
        #expect(result.finished)
        #expect(await wire.writes == 1)
    }
    @Test("create treatment includes the requested icon without another write or grant")
    func create() async throws {
        let wire = IconWire(), plan = try fixture(create: true)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try AssetLibraryFiles.prepareDirectory(directory)
        let store = ProductPageJournalStore(url: directory.appendingPathComponent("run.json")), initial = try store.start(plan: plan, at: now)
        let result = try await ProductPageExecution(client: ASCClient(transport: wire), now: { now }, sleep: {}, identity: identity)
            .execute(plan: plan, store: store, authorization: grant(plan, initial), observeOnly: false)
        #expect(result.finished)
        #expect(await wire.writes == 1)
    }
}

/// Wraps cancellation the way `URLSessionASCTransport` wraps `URLError.cancelled`.
private struct CancellingWire: ASCTransporting {
    let base: IconWire
    let cancelTask: Bool
    func send(_ request: ASCRequest) async throws -> ASCResponse {
        guard request.path == "/v1/builds/build-1/icons" else { return try await base.send(request) }
        if cancelTask { withUnsafeCurrentTask { $0?.cancel() }; return try await base.send(request) }
        throw OpsError(code: .transportError, message: "Request to App Store Connect failed: cancelled",
            details: ["path": .string(request.path), "urlErrorCode": .int(URLError.cancelled.rawValue)])
    }
}
