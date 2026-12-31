import PellarCore
import Foundation
import Testing

@Suite("Phased policy context and old API plan compatibility")
struct PhasedReleasePolicyTests {
    private let now = Date(timeIntervalSince1970: 1_790_000_000)
    private let account = APICredentialIdentity.team(issuerID: "synthetic-issuer", keyID: "SYNTHKEY01")
    private func context(_ action: PhasedReleaseAction, state: String? = nil, versionState: String? = nil) -> PhasedReleasePolicyContext {
        .init(projectID: "synthetic", policySHA256: String(repeating: "a", count: 64), appID: "123", bundleID: "com.example.synthetic",
            versionID: "version-2", platform: "IOS", marketingVersion: "2.0", versionState: versionState ?? ([.configureInactive, .cancelUnstarted].contains(action) ? "PREPARE_FOR_SUBMISSION" : "READY_FOR_DISTRIBUTION"),
            buildID: "build-2", buildNumber: "22", priorReleasedVersionID: "version-1", priorReleasedVersionState: "READY_FOR_DISTRIBUTION",
            action: action, observedAt: ISO8601DateFormatter().string(from: now),
            baseline: action == .configureInactive ? .init() : .init(phaseID: "phase-2", state: state ?? (action == .resume ? "PAUSED" : action == .cancelUnstarted ? "INACTIVE" : "ACTIVE")))
    }
    @Test("all supported actions bind exact method/body and a schema 1.1 protected context", .enabled(if: ProcessInfo.processInfo.environment["PELLAR_OPENAPI_SPEC_PATH"] != nil, "Requires the pinned external Apple schema"), arguments: [PhasedReleaseAction.configureInactive, .pause, .resume, .complete, .cancelUnstarted])
    func exactActions(action: PhasedReleaseAction) throws {
        let context = context(action), builder = try OfficialAPICatalog.bundled().requestBuilder()
        let input = try context.operationInput()
        let plan = try APIMutationPlan.create(input: input, account: account, policyContext: .phasedRelease(context), at: now, builder: builder)
        #expect(plan.draft.schemaVersion == "pellar/1.1.0")
        #expect(try builder.prepare(input).method == (action == .configureInactive ? "POST" : action == .cancelUnstarted ? "DELETE" : "PATCH"))
        try plan.validate(builder: builder)
        let changed = APIOperationInput(operationID: input.operationID, path: input.path, query: input.query, body: ["data": ["type": "appStoreVersionPhasedReleases", "attributes": ["phasedReleaseState": "COMPLETE", "unreviewed": true]]])
        #expect(throws: OpsError.self) { try APIMutationPolicyContext.phasedRelease(context).validate(input: changed) }
    }
    @Test("reset, restart and initial public release cannot be smuggled through phased context")
    func invalidTransitions() throws {
        for context in [context(.pause, state: "COMPLETE"), context(.resume, state: "INACTIVE"),
            context(.complete, state: "INACTIVE", versionState: "PENDING_DEVELOPER_RELEASE"), context(.complete, versionState: "PENDING_DEVELOPER_RELEASE"),
            context(.cancelUnstarted, state: "ACTIVE"), context(.configureInactive, versionState: "READY_FOR_DISTRIBUTION")] {
            #expect(throws: OpsError.self) { try context.validate() }
        }
        for id in ["../version", "a?b", "a#b", "a%2Fb", ".."] { #expect(!PhasedReleasePolicyContext.validResourceID(id)) }
        for counters in [PhasedReleaseBaseline(phaseID: "phase-2", state: "INACTIVE", currentDay: 2),
                         .init(phaseID: "phase-2", state: "INACTIVE", totalPauseDuration: 7)] {
            let base = context(.cancelUnstarted)
            let invalid = PhasedReleasePolicyContext(projectID: base.projectID, policySHA256: base.policySHA256, appID: base.appID, bundleID: base.bundleID,
                versionID: base.versionID, platform: base.platform, marketingVersion: base.marketingVersion, versionState: base.versionState,
                buildID: base.buildID, buildNumber: base.buildNumber, priorReleasedVersionID: base.priorReleasedVersionID,
                priorReleasedVersionState: base.priorReleasedVersionState, action: base.action, observedAt: base.observedAt, baseline: counters)
            #expect(throws: OpsError.self) { _ = try invalid.operationInput() }
        }
    }
    @Test("old specification-bound plans remain immutable and require their original tool")
    func oldSpecificationCannotBeSilentlyUpgraded() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/pellar-api-mutation-plan.json")
        let bytes = try Data(contentsOf: url)
        #expect(throws: Error.self) { _ = try JSONDecoder().decode(APIMutationPlan.self, from: bytes) }
        #expect(try Data(contentsOf: url) == bytes)
    }
    @Test("new Pellar synthetic plan has its independently fixed hash", .enabled(if: ProcessInfo.processInfo.environment["PELLAR_OPENAPI_SPEC_PATH"] != nil, "Requires the pinned external Apple schema"))
    func pellarSyntheticHash() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/pellar-api-mutation-plan-461.json")
        let plan = try JSONDecoder().decode(APIMutationPlan.self, from: Data(contentsOf: url))
        let builder = try OfficialAPICatalog.bundled().requestBuilder()
        try plan.validate(builder: builder)
        #expect(plan.draft.schemaVersion == "pellar/1.0.0" && plan.draft.policyContext == nil)
        #expect(plan.planHash == "6bef8e33941feeb446841df25dc1c0d25c9cd3383c42ab99284fd17d134d3536")
        #expect(!(try CanonicalJSON.object(from: plan.draft)).keys.contains("policyContext"))
    }
    @Test("protected plan files keep exact context and reject unknown nested intent", .enabled(if: ProcessInfo.processInfo.environment["PELLAR_OPENAPI_SPEC_PATH"] != nil, "Requires the pinned external Apple schema"))
    func fileRoundtrip() throws {
        let context = context(.pause), builder = try OfficialAPICatalog.bundled().requestBuilder()
        let plan = try APIMutationPlan.create(input: context.operationInput(), account: account, policyContext: .phasedRelease(context), at: now, builder: builder)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("plan.json")
        try APIMutationFiles.writePlan(plan, builder: builder, to: url)
        #expect(try APIMutationFiles.readPlan(at: url, builder: builder) == plan)
        var object = try CanonicalJSON.object(from: plan)
        if case .object(var draft)? = object["draft"], case .object(var policy)? = draft["policyContext"] {
            policy["releaseEnabled"] = true; draft["policyContext"] = .object(policy); object["draft"] = .object(draft)
        }
        try SecureLocalFile.publishPrivate(CanonicalJSON.data(for: object), at: url.path, replacingExisting: true)
        #expect(throws: OpsError.self) { _ = try APIMutationFiles.readPlan(at: url, builder: builder) }
    }
}
