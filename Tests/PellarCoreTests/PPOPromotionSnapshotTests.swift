import Foundation
import PellarCore
import Testing

@Suite("PPO promotion exact target, state and content boundaries")
struct PPOPromotionSnapshotTests {
    private let old = PPOPromotionMediaIdentity(storage: .libraryAsset, value: "old-image")
    private let new = PPOPromotionMediaIdentity(storage: .legacyChecksum, value: String(repeating: "a", count: 32))

    private func snapshot(state: String = "APPROVED", start: String? = nil, end: String? = nil,
                          versionApp: String = "app-1", platform: String = "IOS", versionState: String = "READY_FOR_DISTRIBUTION",
                          treatment: String = "treatment-1", treatments: [PPOPromotionSnapshot.Treatment]? = nil,
                          effects: [PPOPromotionMediaEffect]? = nil, at: String = "2026-11-17T08:00:00Z") -> PPOPromotionSnapshot {
        .init(projectID: "project", policySHA256: String(repeating: "b", count: 64), bundleID: "example.app", appID: "app-1",
              experiment: .init(id: "experiment-1", appID: "app-1", platform: "IOS", state: state,
                                startDate: start, endDate: end,
                                treatments: treatments ?? [.init(id: "treatment-1", experimentID: "experiment-1")]),
              treatmentID: treatment, version: .init(id: "version-1", appID: versionApp, platform: platform, state: versionState),
              mediaEffects: effects ?? [.init(locale: "en-US", displayGroup: "IPHONE_67", kind: .screenshot,
                                              baseline: [old], replacement: [new])], observedAt: at)
    }

    @Test("promotion POST binds only the selected treatment and version without a synthetic path", .enabled(if: ProcessInfo.processInfo.environment["PELLAR_OPENAPI_SPEC_PATH"] != nil, "Requires the pinned external Apple schema"))
    func exactRequest() throws {
        let value = try snapshot().operationInput()
        #expect(value.path.isEmpty)
        #expect(value.query.isEmpty)
        let context = APIMutationPolicyContext.ppoPromotion(snapshot())
        let plan = try APIMutationPlan.create(input: value, account: .individual(keyID: "synthetic"),
                                             policyContext: context, at: Date(), builder: OfficialAPICatalog.bundled().requestBuilder())
        try OfficialAPIMutationPolicy.requireJournalStart(plan: plan, catalog: .bundled())
        #expect(try JSONDecoder().decode(APIMutationPolicyContext.self, from: CanonicalJSON.data(for: context)) == context)
        let builder = try OfficialAPICatalog.bundled().requestBuilder()
        let request = try builder.prepare(value)
        #expect(request.percentEncodedPath == "/v1/appStoreVersionPromotions")
        #expect(value.body == ["data": ["type": "appStoreVersionPromotions", "relationships": [
            "appStoreVersion": ["data": ["type": "appStoreVersions", "id": "version-1"]],
            "appStoreVersionExperimentTreatment": ["data": ["type": "appStoreVersionExperimentTreatments", "id": "treatment-1"]]]]])
        #expect(throws: OpsError.self) {
            try OfficialAPIMutationPolicy.requireGenericExecution(input: value, catalog: .bundled())
        }
    }

    @Test("running, unknown and inconsistent experiment lifecycle cannot become a promotion grant", arguments: [
        ("APPROVED", "2026-11-16T00:00:00Z", nil),
        ("IN_REVIEW", nil, nil), ("NEW_STATE", nil, nil),
        ("COMPLETED", nil, "2026-11-16T00:00:00Z"),
        ("STOPPED", "2026-11-16T00:00:00Z", nil),
        ("STOPPED", "2026-11-17T01:00:00Z", "2026-11-16T00:00:00Z"),
        ("COMPLETED", "2026-11-16T00:00:00Z", "2026-11-18T00:00:00Z")
    ] as [(String, String?, String?)])
    func lifecycle(_ input: (String, String?, String?)) {
        #expect(throws: OpsError.self) { try snapshot(state: input.0, start: input.1, end: input.2).validate() }
    }

    @Test("ended experiments retain their original dates", arguments: ["STOPPED", "COMPLETED"])
    func ended(_ state: String) throws {
        try snapshot(state: state, start: "2026-11-15T00:00:00.001Z", end: "2026-11-16T00:00:00Z").validate()
    }

    @Test("foreign targets and unknown version states are refused")
    func targetIdentity() {
        #expect(throws: OpsError.self) { try snapshot(versionApp: "other-app").validate() }
        #expect(throws: OpsError.self) { try snapshot(platform: "MAC_OS").validate() }
        #expect(throws: OpsError.self) { try snapshot(versionState: "WAITING_FOR_REVIEW").validate() }
        #expect(throws: OpsError.self) { try snapshot(treatment: "other-treatment").validate() }
        #expect(throws: OpsError.self) { try snapshot(treatments: [.init(id: "treatment-1", experimentID: "foreign")]).validate() }
    }

    @Test("another promoted treatment closes the whole experiment to another promotion")
    func priorPromotion() {
        #expect(throws: OpsError.self) {
            try snapshot(treatments: [.init(id: "treatment-1", experimentID: "experiment-1"),
                                      .init(id: "treatment-2", experimentID: "experiment-1", promotedDate: "2026-11-16T00:00:00Z")]).validate()
        }
    }

    @Test("unknown, duplicate or no-op media cannot stand in for complete effects")
    func mediaProof() {
        let unchanged = PPOPromotionMediaEffect(locale: "en-US", displayGroup: "IPHONE_67", kind: .screenshot,
                                                baseline: [old], replacement: [old])
        #expect(throws: OpsError.self) { try snapshot(effects: []).validate() }
        #expect(throws: OpsError.self) { try snapshot(effects: [unchanged]).validate() }
        let duplicate = PPOPromotionMediaEffect(locale: "en-US", displayGroup: "IPHONE_67", kind: .screenshot,
                                                baseline: [old], replacement: [new, new])
        #expect(throws: OpsError.self) { try snapshot(effects: [duplicate]).validate() }
        #expect(throws: OpsError.self) {
            try snapshot(effects: [.init(locale: "en-US", displayGroup: "IPHONE_67", kind: .preview,
                                         baseline: [], replacement: [.init(storage: .legacyChecksum, value: "unknown")])]).validate()
        }
    }

    @Test("read time is excluded while ordered media effects remain bound to the facts hash")
    func sealedFacts() throws {
        #expect(try snapshot().factsSHA256 == snapshot(at: "2026-11-17T09:00:00Z").factsSHA256)
        let first = PPOPromotionMediaEffect(locale: "en-US", displayGroup: "IPHONE_67", kind: .screenshot,
                                            baseline: [old], replacement: [new, old])
        let reversed = PPOPromotionMediaEffect(locale: "en-US", displayGroup: "IPHONE_67", kind: .screenshot,
                                               baseline: [old], replacement: [old, new])
        #expect(try snapshot(effects: [first]).factsSHA256 != snapshot(effects: [reversed]).factsSHA256)
    }
}
