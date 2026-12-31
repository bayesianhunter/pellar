import PellarASC
import PellarCore
import PellarExecution
import Foundation
import Testing

actor PhasedPolicy: ReleaseProjectPolicyProviding {
    var enabled = true
    var bundle = "com.example.synthetic"
    var appID: String? = "123"
    var team = "SYNTHETIC1"
    var calls = 0
    var holdAfterFirst = false
    func change(enabled: Bool = true, bundle: String = "com.example.synthetic", appID: String? = "123", team: String = "SYNTHETIC1") {
        self.enabled = enabled; self.bundle = bundle; self.appID = appID; self.team = team
    }
    func holdDuringRead() { holdAfterFirst = true }
    func currentPolicy(projectID: String) -> ReleaseProjectPolicySnapshot {
        calls += 1
        return .init(projectID: projectID, expectedBundleIdentifier: bundle, expectedTeamID: team,
            ascAppID: appID, releaseEnabled: enabled && !(holdAfterFirst && calls > 1))
    }
}

actor PhasedWire: ASCTransporting {
    let action: PhasedReleaseAction
    var scenario: String
    var requests: [ASCRequest] = []
    init(_ action: PhasedReleaseAction = .pause, scenario: String = "valid") {
        self.action = action; self.scenario = scenario
    }
    func change(_ scenario: String) { self.scenario = scenario }
    func send(_ request: ASCRequest) throws -> ASCResponse {
        requests.append(request)
        guard request.method == "GET" else { throw OpsError(code: .usageError, message: "Synthetic phased reader attempted a mutation.") }
        let initial = action == .configureInactive || action == .cancelUnstarted
        let versionState = scenario.hasPrefix("version=") ? String(scenario.dropFirst("version=".count))
            : initial ? "PREPARE_FOR_SUBMISSION" : "READY_FOR_DISTRIBUTION"
        func version(_ id: String, state: String, scoped: Bool = false) -> JSONValue {
            var attrs: [String: JSONValue] = ["platform": "IOS", "versionString": "2.0", "appVersionState": .string(state)]
            if scenario == "legacy_alias" && !initial { attrs["appStoreState"] = "READY_FOR_SALE" }
            if scenario == "state_conflict" { attrs["appStoreState"] = "REJECTED" }
            if scenario == "version_unknown" { attrs["appVersionState"] = "FUTURE_STATE" }
            if scoped && scenario == "scoped_platform" { attrs["platform"] = "MAC_OS" }
            if scoped && scenario == "scoped_version" { attrs["versionString"] = "3.0" }
            let includeApp = request.query["include"]?.split(separator: ",").contains("app") == true
            let app: JSONValue = includeApp && scenario != "missing_included_app"
                ? ["data": ["type": "apps", "id": scenario == "wrong_app" ? "456" : "123"]]
                : ["links": ["related": "https://example.invalid/synthetic/app"]]
            return ["id": .string(id), "attributes": .object(attrs), "relationships": [
                "app": app,
                "build": ["data": ["type": "builds", "id": scoped && scenario == "scoped_build" ? "build-2" : "build-1"]]]]
        }
        let document: JSONValue
        switch request.path {
        case "/v1/apps/123":
            document = ["data": ["id": scenario == "app_id" ? "456" : "123", "attributes": ["bundleId": scenario == "bundle" ? "com.example.other" : "com.example.synthetic"]]]
        case "/v1/appStoreVersions/version-1":
            document = ["data": version(scenario == "version_id" ? "version-2" : "version-1", state: versionState)]
        case "/v1/apps/123/appStoreVersions":
            if request.query["filter[versionString]"] != nil {
                let value = version(scenario == "scoped_id" ? "version-2" : "version-1", state: versionState, scoped: true)
                document = ["data": scenario == "duplicate" ? .array([value, value]) : .array([value])]
            } else {
                let prior = version("version-0", state: scenario == "prior_unreleased" ? "PREPARE_FOR_SUBMISSION" : "READY_FOR_DISTRIBUTION")
                document = ["data": scenario == "no_prior" ? [] : .array([prior])]
            }
        case "/v1/builds/build-1":
            var attrs: [String: JSONValue] = ["version": scenario == "new_build_number" ? "21" : "20", "processingState": "VALID", "expired": false, "buildAudienceType": "APP_STORE_ELIGIBLE"]
            if scenario == "invalid" { attrs["processingState"] = "INVALID" }
            if scenario == "expired" { attrs["expired"] = true }
            if scenario == "expired_missing" { attrs.removeValue(forKey: "expired") }
            if scenario == "internal_only" { attrs["buildAudienceType"] = "INTERNAL_ONLY" }
            document = ["data": ["id": scenario == "build_id" ? "build-2" : "build-1", "attributes": .object(attrs)]]
        case "/v1/appStoreVersions/version-1/appStoreVersionPhasedRelease":
            if scenario == "phase500" { return .init(statusCode: 500) }
            if scenario == "resource_null" { return .init(statusCode: 200, body: Data(#"{"data":null}"#.utf8)) }
            if scenario == "confirmed_missing" { return .init(statusCode: 404, body: Data(#"{"errors":[{"code":"NOT_FOUND","status":"404"}]}"#.utf8)) }
            if (action == .configureInactive && scenario != "already" && !scenario.hasPrefix("inactive_")) || scenario == "phase404" { return .init(statusCode: 404) }
            let state: String = switch action { case .configureInactive, .cancelUnstarted: "INACTIVE"; case .resume: "PAUSED"; default: "ACTIVE" }
            var attrs: [String: JSONValue] = ["phasedReleaseState": .string(state), "currentDayNumber": state == "INACTIVE" ? 0 : 2,
                "totalPauseDuration": state == "INACTIVE" ? 0 : scenario == "pause_duration_drift" ? 8 : 7]
            if !initial { attrs["startDate"] = "2026-10-01T00:00:00Z" }
            if scenario == "inactive_started" { attrs["startDate"] = "2026-10-01T00:00:00Z" }
            if scenario == "phase_unknown" { attrs["phasedReleaseState"] = "FUTURE_STATE" }
            if scenario == "phase_null" { attrs["phasedReleaseState"] = .null }
            if scenario == "already" { attrs["phasedReleaseState"] = action.desiredState.map(JSONValue.string) ?? .null }
            if scenario == "inactive" { attrs["phasedReleaseState"] = "INACTIVE"; attrs.removeValue(forKey: "startDate") }
            if scenario == "public_unstarted" { attrs = ["phasedReleaseState": "INACTIVE", "totalPauseDuration": 0, "currentDayNumber": 0] }
            if scenario == "inactive_day" { attrs["currentDayNumber"] = 2 }
            if scenario == "inactive_pause" { attrs["totalPauseDuration"] = 7 }
            if scenario == "inactive_nil" { attrs.removeValue(forKey: "currentDayNumber"); attrs.removeValue(forKey: "totalPauseDuration") }
            if scenario == "complete_paused" { attrs["phasedReleaseState"] = "PAUSED" }
            if scenario == "other_pause" { attrs["phasedReleaseState"] = "PAUSED" }
            document = ["data": ["type": "appStoreVersionPhasedReleases", "id": scenario == "phase_id" ? "phase/unsafe" : scenario == "other_pause" ? "phase-2" : "phase-1", "attributes": .object(attrs)]]
        default:
            throw OpsError(code: .usageError, message: "Unexpected synthetic read route.")
        }
        return .init(statusCode: 200, body: try CanonicalJSON.data(for: document))
    }
}

@Suite("Protected phased release preparation and fresh observation", .enabled(if: ProcessInfo.processInfo.environment["PELLAR_OPENAPI_SPEC_PATH"] != nil, "Requires the pinned external Apple schema"))
struct PhasedReleaseExecutionTests {
    private let date = Date(timeIntervalSince1970: 1_790_000_000)
    private func execution(_ wire: PhasedWire, _ policy: PhasedPolicy) -> PhasedReleaseExecution {
        .init(client: ASCClient(transport: wire), projectPolicy: policy, now: { date })
    }
    private func plan(_ context: PhasedReleasePolicyContext, input: APIOperationInput? = nil) throws -> APIMutationPlan {
        try APIMutationPlan.create(input: input ?? context.operationInput(), account: .team(issuerID: "synthetic", keyID: "SYNTHKEY01"),
            policyContext: .phasedRelease(context), at: date, builder: OfficialAPICatalog.bundled().requestBuilder())
    }

    @Test("five supported actions prepare exact POST/PATCH/DELETE inputs", arguments: [PhasedReleaseAction.configureInactive, .pause, .resume, .complete, .cancelUnstarted])
    func actions(_ action: PhasedReleaseAction) async throws {
        let wire = PhasedWire(action), policy = PhasedPolicy(), executor = execution(wire, policy)
        let context = try await executor.prepare(projectID: "synthetic", versionID: "version-1", action: action)
        #expect(context.appID == "123" && context.buildID == "build-1" && context.priorReleasedVersionID == "version-0")
        let input = try context.operationInput(), builder = try OfficialAPICatalog.bundled().requestBuilder()
        let prepared = try builder.prepare(input)
        #expect(prepared.method == (action == .configureInactive ? "POST" : action == .cancelUnstarted ? "DELETE" : "PATCH"))
        #expect(prepared.percentEncodedPath == (action == .configureInactive ? "/v1/appStoreVersionPhasedReleases" : "/v1/appStoreVersionPhasedReleases/phase-1"))
        #expect(input.query.isEmpty && input.accept == nil)
        if let body = input.body {
            #expect(try APIJSONPointer.value(in: body, at: "/data/attributes/phasedReleaseState") == action.desiredState.map(JSONValue.string))
            if action == .configureInactive {
                #expect(try APIJSONPointer.value(in: body, at: "/data/relationships/appStoreVersion/data/id") == "version-1")
            } else { #expect(try APIJSONPointer.value(in: body, at: "/data/id") == "phase-1") }
        } else { #expect(action == .cancelUnstarted) }
        if action != .configureInactive { #expect(context.baseline.totalPauseDuration == (action == .cancelUnstarted ? 0 : 7)) }
        try await executor.validate(plan: plan(context))
        #expect(await wire.requests.allSatisfy { $0.method == "GET" })
    }

    @Test("explicit null configuration is an absent baseline for configure only")
    func explicitNullBaseline() async throws {
        let wire = PhasedWire(.configureInactive, scenario: "resource_null"), policy = PhasedPolicy()
        let executor = execution(wire, policy)
        let context = try await executor.prepare(projectID: "synthetic", versionID: "version-1", action: .configureInactive)
        #expect(context.baseline.phaseID == nil)
        try await executor.validate(plan: plan(context))
        let pauseWire = PhasedWire(.pause, scenario: "resource_null")
        await #expect(throws: OpsError.self) {
            _ = try await execution(pauseWire, policy).prepare(projectID: "synthetic", versionID: "version-1", action: .pause)
        }
        #expect(await wire.requests.allSatisfy { $0.method == "GET" })
        #expect(await pauseWire.requests.allSatisfy { $0.method == "GET" })
    }

    @Test("phasing can be configured and removed throughout Apple's supported pre-release update states",
        arguments: ["PREPARE_FOR_SUBMISSION", "WAITING_FOR_REVIEW", "IN_REVIEW", "WAITING_FOR_EXPORT_COMPLIANCE",
                    "PENDING_DEVELOPER_RELEASE", "DEVELOPER_REJECTED", "REJECTED", "METADATA_REJECTED"])
    func configurationStages(_ state: String) async throws {
        for action in [PhasedReleaseAction.configureInactive, .cancelUnstarted] {
            let wire = PhasedWire(action, scenario: "version=" + state), executor = execution(wire, PhasedPolicy())
            let context = try await executor.prepare(projectID: "synthetic", versionID: "version-1", action: action)
            #expect(context.versionState == state)
            try await executor.validate(plan: plan(context))
            await wire.change("version=" + (state == "REJECTED" ? "IN_REVIEW" : "REJECTED"))
            await #expect(throws: OpsError.self) { try await executor.validate(plan: plan(context)) }
            #expect(await wire.requests.allSatisfy { $0.method == "GET" })
        }
    }

    @Test("only an already public binary may immediately complete an inactive rollout")
    func completePublicUpdate() async throws {
        let wire = PhasedWire(.complete, scenario: "public_unstarted"), executor = execution(wire, PhasedPolicy())
        let context = try await executor.prepare(projectID: "synthetic", versionID: "version-1", action: .complete)
        #expect(context.baseline.state == "INACTIVE")
        try await executor.validate(plan: plan(context))
        await wire.change("already")
        #expect(try await PhasedReleaseExecution.matches(context, transport: wire))
        #expect(await wire.requests.allSatisfy { $0.method == "GET" })
    }

    @Test("phased readback binds version, app and prior phase ID and needs explicit absence to verify deletion")
    func readbackProof() async throws {
        let pause = PhasedWire(), cancel = PhasedWire(.cancelUnstarted)
        let a = try await execution(pause, PhasedPolicy()).prepare(projectID: "synthetic", versionID: "version-1", action: .pause)
        let b = try await execution(cancel, PhasedPolicy()).prepare(projectID: "synthetic", versionID: "version-1", action: .cancelUnstarted)
        for scenario in ["valid", "other_pause", "phase404", "resource_null", "wrong_app"] {
            await pause.change(scenario)
            let matched = try await PhasedReleaseExecution.matches(a, transport: pause)
            #expect(!matched)
        }
        for scenario in ["phase404", "wrong_app", "valid", "confirmed_missing", "resource_null"] {
            await cancel.change(scenario)
            let matched = try await PhasedReleaseExecution.matches(b, transport: cancel)
            #expect(matched == ["resource_null", "confirmed_missing"].contains(scenario))
        }
    }

    @Test("wrong observations and unproven builds cannot prepare", arguments: ["app_id", "bundle", "version_id", "wrong_app", "missing_included_app", "scoped_id", "scoped_platform", "scoped_version", "scoped_build", "duplicate", "build_id", "invalid", "expired", "expired_missing", "internal_only", "no_prior", "prior_unreleased", "phase404", "phase500", "phase_unknown", "phase_null", "phase_id", "state_conflict", "version_unknown", "inactive"])
    func rejectedObservations(_ scenario: String) async throws {
        let wire = PhasedWire(scenario: scenario), policy = PhasedPolicy()
        await #expect(throws: OpsError.self) { _ = try await execution(wire, policy).prepare(projectID: "synthetic", versionID: "version-1", action: .pause) }
        #expect(await wire.requests.allSatisfy { $0.method == "GET" })
    }

    @Test("holds, mismatched registry identity and unsafe route IDs cause zero reads", arguments: ["hold", "app", "unsafe_app", "unsafe_version", "missing_app"])
    func policyAndRoutes(_ scenario: String) async throws {
        let wire = PhasedWire(), policy = PhasedPolicy()
        if scenario == "hold" { await policy.change(enabled: false) }
        if scenario == "missing_app" { await policy.change(appID: nil) }
        let app: String? = scenario == "app" ? "456" : scenario == "unsafe_app" ? "123/other" : nil
        let version = scenario == "unsafe_version" ? "../version-1" : "version-1"
        await #expect(throws: OpsError.self) { _ = try await execution(wire, policy).prepare(projectID: "synthetic", appID: app, versionID: version, action: .pause) }
        #expect(await wire.requests.isEmpty)
    }

    @Test("explicit app is usable only with matching bundle and current enabled policy")
    func explicitApp() async throws {
        let wire = PhasedWire(), policy = PhasedPolicy()
        await policy.change(appID: nil)
        _ = try await execution(wire, policy).prepare(projectID: "synthetic", appID: "123", versionID: "version-1", action: .pause)
        await policy.change(bundle: "com.example.other", appID: nil)
        await #expect(throws: OpsError.self) { _ = try await execution(wire, policy).prepare(projectID: "synthetic", appID: "123", versionID: "version-1", action: .pause) }
    }

    @Test("only phase 404 means absent; server failure is preserved")
    func absence() async throws {
        let policy = PhasedPolicy(), absent = PhasedWire(.configureInactive)
        let context = try await execution(absent, policy).prepare(projectID: "synthetic", versionID: "version-1", action: .configureInactive)
        #expect(context.baseline.phaseID == nil)
        do {
            _ = try await execution(PhasedWire(.configureInactive, scenario: "phase500"), policy).prepare(projectID: "synthetic", versionID: "version-1", action: .configureInactive)
            Issue.record("A phase server failure was accepted as absence")
        } catch let error as OpsError { #expect(error.details?["httpStatus"] == .int(500)) }
    }

    @Test("unstarted cancellation rejects an observed start date")
    func contradictoryStartDate() async throws {
        let wire = PhasedWire(.cancelUnstarted, scenario: "inactive_started"), policy = PhasedPolicy()
        await #expect(throws: OpsError.self) { _ = try await execution(wire, policy).prepare(projectID: "synthetic", versionID: "version-1", action: .cancelUnstarted) }
    }

    @Test("positive inactive counters are contradictions, never already satisfied", arguments: ["inactive_day", "inactive_pause"])
    func contradictoryInactiveCounters(_ scenario: String) async throws {
        for action in [PhasedReleaseAction.configureInactive, .cancelUnstarted] {
            let wire = PhasedWire(action, scenario: scenario), policy = PhasedPolicy()
            do {
                _ = try await execution(wire, policy).prepare(projectID: "synthetic", versionID: "version-1", action: action)
                Issue.record("An INACTIVE resource with a positive counter was accepted")
            } catch let error as OpsError { #expect(error.details?["alreadySatisfied"] != .bool(true)) }
        }
    }

    @Test("nil inactive counters still support unstarted cancellation")
    func nilInactiveCounters() async throws {
        let wire = PhasedWire(.cancelUnstarted, scenario: "inactive_nil"), policy = PhasedPolicy()
        let context = try await execution(wire, policy).prepare(projectID: "synthetic", versionID: "version-1", action: .cancelUnstarted)
        #expect(context.baseline.currentDay == nil && context.baseline.totalPauseDuration == nil)
    }

    @Test("legacy read signatures preserve queries while explicit includes supply app data")
    func appRelationshipIncludes() async throws {
        let wire = PhasedWire(), client = ASCClient(transport: wire)
        let get: (String) async throws -> ASCAppStoreVersionResource = client.getAppStoreVersion(id:)
        let exact: (String, String, String) async throws -> [ASCAppStoreVersionResource] = client.listAppStoreVersions(appID:marketingVersion:platform:)
        let history: (String, String, Int) async throws -> [ASCAppStoreVersionResource] = client.listAppStoreVersions(appID:platform:limit:)
        let global = try await get("version-1"), scoped = try await exact("123", "2.0", "IOS"), prior = try await history("123", "IOS", 200)
        #expect(global.relationships?.app != nil && global.relationships?.app?.data == nil)
        #expect(scoped.first?.relationships?.app?.data == nil && prior.first?.relationships?.app?.data == nil)
        let old = await wire.requests
        #expect(old[0].query == ["include": "build"])
        #expect(old[1].query == ["filter[versionString]": "2.0", "filter[platform]": "IOS", "include": "build", "limit": "200"])
        #expect(old[2].query == ["filter[platform]": "IOS", "limit": "200"])
        let included = try await client.getAppStoreVersion(id: "version-1", includeApp: true)
        let includedScoped = try await client.listAppStoreVersions(appID: "123", marketingVersion: "2.0", platform: "IOS", includeApp: true)
        let includedPrior = try await client.listAppStoreVersions(appID: "123", platform: "IOS", includeApp: true)
        #expect(included.relationships?.app?.data?.id == "123")
        #expect(includedScoped.first?.relationships?.app?.data?.id == "123" && includedPrior.first?.relationships?.app?.data?.id == "123")
        let context = try await execution(wire, PhasedPolicy()).prepare(projectID: "synthetic", versionID: "version-1", action: .pause)
        #expect(context.appID == "123")
        let reads = Array((await wire.requests).dropFirst(old.count))
        #expect(reads.filter { $0.path == "/v1/appStoreVersions/version-1" }.allSatisfy { $0.query["include"] == "app,build" })
        #expect(reads.filter { $0.path == "/v1/apps/123/appStoreVersions" && $0.query["filter[versionString]"] != nil }.allSatisfy { $0.query["include"] == "app,build" })
        #expect(reads.filter { $0.path == "/v1/apps/123/appStoreVersions" && $0.query["filter[versionString]"] == nil }.allSatisfy { $0.query["include"] == "app" })
    }

    @Test("already satisfied observations never become fake actions", arguments: [PhasedReleaseAction.configureInactive, .pause, .resume, .complete, .cancelUnstarted])
    func noOp(_ action: PhasedReleaseAction) async throws {
        let wire = PhasedWire(action, scenario: action == .cancelUnstarted ? "phase404" : "already"), policy = PhasedPolicy()
        do {
            _ = try await execution(wire, policy).prepare(projectID: "synthetic", versionID: "version-1", action: action)
            Issue.record("An already satisfied action was prepared")
        } catch let error as OpsError {
            #expect(error.code == .interactionRequired && error.details?["alreadySatisfied"] == .bool(true))
        }
        #expect(await wire.requests.allSatisfy { $0.method == "GET" })
    }

    @Test("fresh validation rejects baseline, build and policy drift", arguments: ["pause_duration_drift", "new_build_number", "policy", "hold"])
    func drift(_ scenario: String) async throws {
        let wire = PhasedWire(), policy = PhasedPolicy(), executor = execution(wire, policy)
        let context = try await executor.prepare(projectID: "synthetic", versionID: "version-1", action: .pause)
        let sealed = try plan(context)
        if scenario == "policy" { await policy.change(team: "OTHERTEAM1") }
        else if scenario == "hold" { await policy.change(enabled: false) }
        else { await wire.change(scenario) }
        await #expect(throws: OpsError.self) { try await executor.validate(plan: sealed) }
        #expect(await wire.requests.allSatisfy { $0.method == "GET" })
    }

    @Test("policy is reloaded after observation, and legacy aliases agree")
    func finalPolicyAndAliases() async throws {
        let wire = PhasedWire(scenario: "legacy_alias"), policy = PhasedPolicy()
        _ = try await execution(wire, policy).prepare(projectID: "synthetic", versionID: "version-1", action: .pause)
        let held = PhasedPolicy(); await held.holdDuringRead()
        await #expect(throws: OpsError.self) { _ = try await execution(PhasedWire(), held).prepare(projectID: "synthetic", versionID: "version-1", action: .pause) }
        #expect(await held.calls == 2)
    }

    @Test("completion from paused is supported and observation time is not a fact")
    func pausedCompletionAndTime() async throws {
        let wire = PhasedWire(.complete, scenario: "complete_paused"), policy = PhasedPolicy()
        let context = try await execution(wire, policy).prepare(projectID: "synthetic", versionID: "version-1", action: .complete)
        #expect(context.baseline.state == "PAUSED")
        let later = PhasedReleaseExecution(client: ASCClient(transport: wire), projectPolicy: policy,
            now: { date.addingTimeInterval(60) })
        try await later.validate(plan: plan(context))
    }

    @Test("missing context and altered exact inputs are rejected before fresh reads")
    func exactInput() async throws {
        let wire = PhasedWire(), policy = PhasedPolicy(), executor = execution(wire, policy)
        let context = try await executor.prepare(projectID: "synthetic", versionID: "version-1", action: .pause)
        let original = try plan(context), before = await wire.requests.count
        for pointer in ["/draft/input/query", "/draft/input/path", "/draft/input/body/data/attributes"] {
            let replacement: JSONValue = pointer.hasSuffix("query") ? ["extra": "value"] : pointer.hasSuffix("path") ? ["id": "other"] : ["phasedReleaseState": "PAUSED", "extra": true]
            let object = JSONValue.object(try CanonicalJSON.object(from: original))
            let altered = try APIJSONPointer.replacing(in: object, at: pointer, with: replacement)
            let forged = try JSONDecoder().decode(APIMutationPlan.self, from: CanonicalJSON.data(for: altered))
            await #expect(throws: OpsError.self) { try await executor.validate(plan: forged) }
        }
        let bare = try APIMutationPlan.create(input: context.operationInput(), account: .team(issuerID: "synthetic", keyID: "SYNTHKEY01"),
            at: date, builder: OfficialAPICatalog.bundled().requestBuilder())
        await #expect(throws: OpsError.self) { try await executor.validate(plan: bare) }
        #expect(await wire.requests.count == before)
    }
}
