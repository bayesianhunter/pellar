import Foundation
import PellarASC
import PellarCore
import PellarExecution
import Testing
@testable import PellarCLI

private struct PromotionPolicy: ReleaseProjectPolicyProviding {
    func currentPolicy(projectID: String) async throws -> ReleaseProjectPolicySnapshot {
        .init(projectID: projectID, expectedBundleIdentifier: "example.app", ascAppID: "app-1", releaseEnabled: true)
    }
}

private actor PromotionWire: ASCTransporting {
    var scenario: String
    var promoted = false
    var writes = 0
    let appID: String
    init(_ scenario: String = "valid", appID: String = "app-1") { self.scenario = scenario; self.appID = appID }
    func change(_ scenario: String) { self.scenario = scenario }
    func send(_ request: ASCRequest) throws -> ASCResponse {
        func relation(_ type: String, _ id: String) -> JSONValue { ["data": ["type": .string(type), "id": .string(id)]] }
        func row(_ type: String, _ id: String, _ attrs: [String: JSONValue] = [:], _ rels: [String: JSONValue] = [:]) -> JSONValue {
            ["type": .string(type), "id": .string(id), "attributes": .object(attrs), "relationships": .object(rels)]
        }
        var document: JSONValue
        if request.method != "GET" {
            writes += 1; promoted = true
            if scenario == "lost" { throw URLError(.networkConnectionLost) }
            document = ["data": row("appStoreVersionPromotions", "promotion-1", [:], [
                "appStoreVersion": relation("appStoreVersions", "version-1"),
                "appStoreVersionExperimentTreatment": relation("appStoreVersionExperimentTreatments", "treatment-1")])]
            return .init(statusCode: 201, headers: ["Content-Type": "application/json"], body: try CanonicalJSON.data(for: document))
        }
        switch request.path {
        case "/v1/apps/\(appID)": document = ["data": row("apps", appID, ["bundleId": "example.app"])]
        case "/v2/appStoreVersionExperiments/experiment-1":
            var attrs: [String: JSONValue] = ["platform": "IOS", "state": "APPROVED"]
            if scenario == "running" { attrs["startDate"] = "2026-11-16T00:00:00Z" }
            document = ["data": row("appStoreVersionExperiments", "experiment-1", attrs, ["app": relation("apps", appID)])]
        case "/v1/appStoreVersions/version-1":
            document = ["data": row("appStoreVersions", "version-1", ["platform": "IOS", "appVersionState": "READY_FOR_DISTRIBUTION"],
                                    ["app": relation("apps", scenario == "foreign" ? "app-2" : appID)])]
        case "/v2/appStoreVersionExperiments/experiment-1/appStoreVersionExperimentTreatments":
            var attrs: [String: JSONValue] = [:]
            if promoted || scenario == "already" { attrs["promotedDate"] = "2026-11-17T08:00:00.001Z" }
            document = ["data": [row("appStoreVersionExperimentTreatments", "treatment-1", attrs,
                                      ["appStoreVersionExperimentV2": relation("appStoreVersionExperiments", "experiment-1")])]]
        case "/v1/appStoreVersionExperimentTreatments/treatment-1":
            document = ["data": row("appStoreVersionExperimentTreatments", "treatment-1", promoted ? ["promotedDate": "2026-11-17T08:00:00.001Z"] : [:],
                                    ["appStoreVersionExperimentV2": relation("appStoreVersionExperiments", "experiment-1")])]
        case "/v1/appStoreVersions/version-1/appStoreVersionLocalizations":
            document = ["data": [row("appStoreVersionLocalizations", "target-locale", ["locale": "en-US"], ["appStoreVersion": relation("appStoreVersions", "version-1")])]]
        case "/v1/appStoreVersionExperimentTreatments/treatment-1/appStoreVersionExperimentTreatmentLocalizations":
            document = ["data": [row("appStoreVersionExperimentTreatmentLocalizations", "source-locale", ["locale": scenario == "locale" ? "fr-FR" : "en-US"],
                                      ["appStoreVersionExperimentTreatment": relation("appStoreVersionExperimentTreatments", "treatment-1")])]]
            if scenario == "incomplete" { document = ["data": [], "meta": ["paging": ["total": 1]]] }
            if scenario == "foreign_next" { document = ["data": [], "links": ["next": .string("https://example.invalid" + request.path + "?cursor=x")]] }
        case "/v1/appStoreVersionLocalizations/target-locale/appScreenshotSets":
            document = ["data": [row("appScreenshotSets", "target-set", ["screenshotDisplayType": "APP_IPHONE_67"],
                                      ["appStoreVersionLocalization": relation("appStoreVersionLocalizations", "target-locale")])]]
        case "/v1/appStoreVersionExperimentTreatmentLocalizations/source-locale/appScreenshotSets":
            document = ["data": [row("appScreenshotSets", "source-set", ["screenshotDisplayType": "APP_IPHONE_67"],
                                      ["appStoreVersionExperimentTreatmentLocalization": relation("appStoreVersionExperimentTreatmentLocalizations", "source-locale")])]]
        case "/v1/appScreenshotSets/target-set/appScreenshots", "/v1/appScreenshotSets/source-set/appScreenshots":
            let source = request.path.contains("source-set")
            let checksum = String(repeating: source || promoted ? (scenario == "drift" && source ? "c" : "b") : "a", count: 32)
            document = ["data": [row("appScreenshots", source ? "source-image" : "target-image",
                                      ["sourceFileChecksum": .string(checksum), "assetDeliveryState": ["state": scenario == "processing" ? "PROCESSING" : "COMPLETE"]],
                                      ["appScreenshotSet": relation("appScreenshotSets", source ? "source-set" : "target-set")])]]
        case "/v1/appScreenshotSets/target-set", "/v1/appScreenshotSets/source-set":
            let source = request.path.contains("source-set")
            document = ["data": row("appScreenshotSets", source ? "source-set" : "target-set", [:],
                                    ["appScreenshots": ["data": [["type": "appScreenshots", "id": source ? "source-image" : "target-image"]]]])]
        case "/v1/appAssetLibraryImages/library-image":
            let state: JSONValue = scenario == "library_rejected" ? "REJECTED" : "PREPARE_FOR_SUBMISSION"
            document = ["data": row("appAssetLibraryImages", "library-image", ["state": state])]
        default:
            if request.path.hasSuffix("/placements"), scenario.hasPrefix("library") {
                let source = request.path.contains("TreatmentLocalizations")
                let parent = source ? ("appStoreVersionExperimentTreatmentLocalization", "appStoreVersionExperimentTreatmentLocalizations", "source-locale")
                    : ("appStoreVersionLocalization", "appStoreVersionLocalizations", "target-locale")
                document = ["data": [row("appAssetLibraryPlacements", source ? "source-placement" : "target-placement",
                    ["placementType": "APP_SCREENSHOT", "placementGroup": "APP_IPHONE_67", "state": "PARENT_PREPARE_FOR_SUBMISSION"],
                    [parent.0: relation(parent.1, parent.2), "image": relation("appAssetLibraryImages", "library-image")])]]
            } else if request.path.hasSuffix("/placements") || request.path.hasSuffix("/appPreviewSets") { document = ["data": []] }
            else { throw OpsError(code: .configurationError, message: "Unexpected synthetic promotion request: " + request.path) }
        }
        return .init(statusCode: 200, headers: ["Content-Type": "application/json"], body: try CanonicalJSON.data(for: document))
    }
}

@Suite("PPO promotion preparation, dispatch and observation", .enabled(if: ProcessInfo.processInfo.environment["PELLAR_OPENAPI_SPEC_PATH"] != nil, "Requires the pinned external Apple schema"))
struct PPOPromotionExecutionTests {
    @Test("newcomer N3 keeps promotion and icon grants separate and observes their original unknown runs")
    func newcomerN3() async throws {
        let home = try NewcomerCLIReplay(bundle: "example.app", appID: "101")
        defer { try? home.save("n3", facts: ["completed": false]); home.cleanup() }
        let wire = PromotionWire(appID: "101")
        let args = ["ppo-promotions", "prepare", "--experiment", "experiment-1", "--treatment", "treatment-1", "--version-id", "version-1"] + home.context
        let prepared = try await home.invoke(args, wire: wire)
        try await home.reachGrant(prepared, wire: wire)
        #expect(await wire.writes == 0)
        let (planPath, journalPath) = try NewcomerCLIReplay.location(prepared)
        let builder = try OfficialAPICatalog.bundled().requestBuilder()
        let plan = try APIMutationFiles.readPlan(at: planPath, builder: builder)
        let store = APIMutationJournalStore(url: journalPath, builder: builder), journal = try store.load(plan: plan)
        #expect(plan.draft.account == home.identity)
        let current = Date(), formatter = ISO8601DateFormatter()
        let grant = APIMutationAuthorization(planHash: plan.planHash, runID: journal.runID, authorizationID: "synthetic-promotion-consent",
            confirmationText: "Promote only the exact previewed treatment media to version-1",
            authorizedAt: formatter.string(from: current.addingTimeInterval(-1)), expiresAt: formatter.string(from: current.addingTimeInterval(600)))
        let grantPath = home.root.appendingPathComponent("promotion.authorization.json")
        try APIMutationFiles.writeAuthorization(grant, plan: plan, runID: journal.runID, at: current, to: grantPath)
        await wire.change("lost")
        _ = try await home.invoke(["api", "run", "apply", "--run-id", journal.runID, "--authorization", grantPath.path] + home.context,
                                  wire: wire, success: false)
        let observed = try await home.invoke(["ppo-promotions", "status", "--run-id", journal.runID,
                                              "--registry-directory", home.registry.path, "--profile", "chosen"], wire: wire)
        guard case .object(let facts)? = NewcomerCLIReplay.data(observed)["businessObservation"] else { Issue.record("Missing promotion readback"); return }
        #expect(facts["state"] == "effects_observed" && facts["attribution"] == "not_verified")
        #expect(await wire.writes == 1)
        let running = PromotionWire("running", appID: "101")
        let blocked = try await home.invoke(args, wire: running, success: false)
        let runningWrites = await running.writes
        #expect(!blocked.ok && runningWrites == 0)

        let iconWire = IconWire("lost", appID: "101")
        let icon = try await home.invoke(["experiments", "icon-prepare", "--app", "101", "--experiment", "experiment-1",
                                          "--treatment", "treatment-1", "--icon-name", "Blue", "--project", "scenario", "--profile", "chosen"], wire: iconWire)
        try await home.reachGrant(icon, wire: iconWire)
        let (iconPlanPath, iconJournalPath) = try NewcomerCLIReplay.location(icon)
        let iconPlan = try ProductPageFiles.readPlan(iconPlanPath), iconStore = ProductPageJournalStore(url: iconJournalPath)
        let iconRun = try iconStore.load(plan: iconPlan), iconGrant = try home.pageGrant(iconPlan, journal: iconRun)
        #expect(iconRun.runID != journal.runID)
        let iconContext = ["--project", "scenario", "--profile", "chosen"]
        _ = try await home.invoke(["product-pages", "run", "resume", "--run-id", iconRun.runID, "--authorization", iconGrant.path] + iconContext,
                                  wire: iconWire, success: false)
        _ = try await home.invoke(["product-pages", "run", "reconcile", "--run-id", iconRun.runID] + iconContext, wire: iconWire)
        #expect(try iconStore.load(plan: iconPlan).finished)
        #expect(await iconWire.writes == 1)
        try home.save("n3", facts: ["completed": true, "identity": home.identity.json,
            "promotionRunID": .string(journal.runID), "iconRunID": .string(iconRun.runID), "promotionWrites": 1, "iconWrites": 1,
            "runningPromotionBlocked": true, "unknownNotReplayed": true,
            "boundary": "Synthetic copied-media and icon-field readback only; customer visibility and icon binary inclusion remain unverified. Stop policy was not relaxed."])
    }
    private let now = Date(timeIntervalSince1970: 1_795_000_000)
    private let identity = APICredentialIdentity.individual(keyID: "synthetic-key")

    private func workflow(_ wire: PromotionWire) throws -> PPOPromotionExecution {
        .init(transport: wire, catalog: try .bundled(), projectPolicy: PromotionPolicy(), now: { now })
    }
    private func prepare(_ wire: PromotionWire) async throws -> APIMutationPlan {
        let snapshot = try await workflow(wire).prepare(projectID: "project", experimentID: "experiment-1", treatmentID: "treatment-1", versionID: "version-1")
        return try .create(input: snapshot.operationInput(), account: identity, policyContext: .ppoPromotion(snapshot), at: now,
                           builder: OfficialAPICatalog.bundled().requestBuilder())
    }
    private func run(_ plan: APIMutationPlan, directory: URL) throws -> (APIMutationJournalStore, APIMutationAuthorization) {
        try AssetLibraryFiles.prepareDirectory(directory)
        let store = try APIMutationJournalStore(url: directory.appendingPathComponent("run.json"), builder: OfficialAPICatalog.bundled().requestBuilder())
        let journal = try store.start(plan: plan, at: now)
        let grant = APIMutationAuthorization(planHash: plan.planHash, runID: journal.runID, authorizationID: "confirmed",
            confirmationText: "Apply only this exact treatment media to version-1", authorizedAt: ISO8601DateFormatter().string(from: now),
            expiresAt: ISO8601DateFormatter().string(from: now.addingTimeInterval(3600)))
        return (store, grant)
    }

    @Test("a promotion uses one dispatch, reads copied media by checksum and cannot replay")
    func success() async throws {
        let wire = PromotionWire(), plan = try await prepare(wire)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let (store, grant) = try run(plan, directory: directory)
        let engine = OfficialAPIMutationExecution(transport: wire, identity: identity, catalog: try .bundled(), projectPolicy: PromotionPolicy(), now: { now })
        let result = try await engine.apply(plan: plan, authorization: grant, store: store)
        #expect(result.journal.status == "http_succeeded")
        #expect(result.businessObservation?["state"] == "effects_observed")
        #expect(result.businessObservation?["customerVisibility"] == "not_verified")
        await #expect(throws: OpsError.self) { _ = try await engine.apply(plan: plan, authorization: grant, store: store) }
        #expect(await wire.writes == 1)
    }

    @Test("running, foreign, incomplete or unprocessed inputs never dispatch", arguments: ["running", "foreign", "already", "locale", "incomplete", "foreign_next", "processing"])
    func blocked(_ scenario: String) async throws {
        let wire = PromotionWire(scenario)
        await #expect(throws: OpsError.self) { _ = try await prepare(wire) }
        #expect(await wire.writes == 0)
    }

    @Test("library media still awaiting its own review is processed for promotion; rejected media is not", arguments: [("library", true), ("library_rejected", false)])
    func libraryMediaStates(_ scenario: String, _ accepted: Bool) async throws {
        let wire = PromotionWire(scenario)
        if accepted { _ = try await prepare(wire) } else { await #expect(throws: OpsError.self) { _ = try await prepare(wire) } }
        #expect(await wire.writes == 0)
    }

    @Test("media drift before intent invalidates an earlier exact grant")
    func drift() async throws {
        let wire = PromotionWire(), plan = try await prepare(wire)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let (store, grant) = try run(plan, directory: directory)
        await wire.change("drift")
        let engine = OfficialAPIMutationExecution(transport: wire, identity: identity, catalog: try .bundled(), projectPolicy: PromotionPolicy(), now: { now })
        await #expect(throws: OpsError.self) { _ = try await engine.apply(plan: plan, authorization: grant, store: store) }
        #expect(try store.load(plan: plan).intent == nil)
        #expect(await wire.writes == 0)
    }

    @Test("a lost response leaves unknown attribution even when effects can be observed")
    func lostResponse() async throws {
        let wire = PromotionWire(), plan = try await prepare(wire)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let (store, grant) = try run(plan, directory: directory)
        await wire.change("lost")
        let engine = OfficialAPIMutationExecution(transport: wire, identity: identity, catalog: try .bundled(), projectPolicy: PromotionPolicy(), now: { now })
        await #expect(throws: OpsError.self) { _ = try await engine.apply(plan: plan, authorization: grant, store: store) }
        let journal = try store.load(plan: plan)
        #expect(journal.status == "unknown")
        let facts = try await workflow(wire).observe(plan: plan, journal: journal)
        #expect(facts["state"] == "effects_observed" && facts["attribution"] == "not_verified")
        await #expect(throws: OpsError.self) { _ = try await engine.apply(plan: plan, authorization: grant, store: store) }
        #expect(await wire.writes == 1)
    }
}
