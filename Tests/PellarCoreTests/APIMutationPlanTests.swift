import PellarCore
import Foundation
import Testing

@Suite("Exact official mutation plans and runtime bindings", .enabled(if: ProcessInfo.processInfo.environment["PELLAR_OPENAPI_SPEC_PATH"] != nil, "Requires the pinned external Apple schema"))
struct APIMutationPlanTests {
    private let account = APICredentialIdentity.team(issuerID: "synthetic-issuer", keyID: "SYNTHKEY01")
    private let now = Date(timeIntervalSince1970: 1_790_000_000)
    private func input(secret: JSONValue) throws -> APIOperationInput {
        let catalog = try OfficialAPICatalog.bundled()
        let operation = try #require(catalog.operations.first { $0.method == "PATCH" && $0.path == "/v1/webhooks/{id}" })
        return .init(operationID: operation.operationID, path: ["id": "hook-1"],
            body: ["data": ["type": "webhooks", "id": "hook-1", "attributes": ["secret": secret]]])
    }
    @Test("plaintext secrets fail; exact locators resolve without entering the persisted plan")
    func runtimeBinding() throws {
        let builder = try OfficialAPICatalog.bundled().requestBuilder()
        #expect(throws: OpsError.self) { _ = try APIMutationPlan.create(input: input(secret: "never-persist-this"), account: account, at: now, builder: builder) }
        let binding = APIRuntimeValueBinding(bodyPointer: "/data/attributes/secret", service: "com.example.synthetic")
        let plan = try APIMutationPlan.create(input: input(secret: .string(APIMutationPlan.runtimePlaceholder)), account: account, runtimeBindings: [binding], at: now, builder: builder)
        let request = try plan.resolvingRuntimeValues(builder: builder) { _ in "synthetic-runtime-secret" }
        let body = try #require(request.body)
        #expect(try APIJSONPointer.value(in: body, at: binding.bodyPointer) == "synthetic-runtime-secret")
        #expect(!(try CanonicalJSON.string(for: plan)).contains("synthetic-runtime-secret"))
        #expect(throws: OpsError.self) { _ = try APIMutationPlan.create(input: input(secret: .string(APIMutationPlan.runtimePlaceholder)), account: account, at: now, builder: builder) }
        #expect(throws: OpsError.self) { _ = try APIMutationPlan.create(input: input(secret: "literal"), account: account, runtimeBindings: [binding], at: now, builder: builder) }
        let base = try input(secret: .null)
        let hiddenTarget = APIOperationInput(operationID: base.operationID, path: base.path,
            body: ["data": ["type": "webhooks", "id": .string(APIMutationPlan.runtimePlaceholder), "attributes": ["name": "Visible change"]]])
        #expect(throws: OpsError.self) {
            _ = try APIMutationPlan.create(input: hiddenTarget, account: account,
                runtimeBindings: [.init(bodyPointer: "/data/id", service: "com.example.hidden-target")], at: now, builder: builder)
        }
    }
    @Test("null clearing is explicit; changed payload, identity or locator changes the plan hash")
    func bindingHash() throws {
        let builder = try OfficialAPICatalog.bundled().requestBuilder()
        let clear = try APIMutationPlan.create(input: input(secret: .null), account: account, at: now, builder: builder)
        let other = try APIMutationPlan.create(input: input(secret: .null), account: .team(issuerID: "other-issuer", keyID: "SYNTHKEY01"), at: now, builder: builder)
        #expect(clear.planHash != other.planHash)
        let grant = APIMutationAuthorization(planHash: clear.planHash, runID: UUID().uuidString.lowercased(), authorizationID: "consent-1", confirmationText: "Clear the named synthetic webhook secret", authorizedAt: ISO8601DateFormatter().string(from: now), expiresAt: ISO8601DateFormatter().string(from: now.addingTimeInterval(600)))
        #expect(throws: OpsError.self) { try grant.validate(plan: other, runID: grant.runID, at: now) }
        let individual = try APIMutationPlan.create(input: input(secret: .null), account: .individual(keyID: account.keyID), at: now, builder: builder)
        #expect(individual.planHash != clear.planHash)
        #expect(throws: OpsError.self) { try grant.validate(plan: individual, runID: grant.runID, at: now) }
        #expect(throws: OpsError.self) { try grant.validate(plan: clear, runID: UUID().uuidString, at: now) }
        #expect(throws: OpsError.self) { try grant.validate(plan: clear, runID: grant.runID, at: now.addingTimeInterval(601)) }
    }
    @Test("Readback copy stays in discovery while the seal and exact route remain independently verifiable")
    func readbackBinding() throws {
        let catalog = try OfficialAPICatalog.bundled(), builder = try catalog.requestBuilder()
        let input = APIOperationInput(operationID: "subscriptionPrices_deleteInstance", path: ["id": "price"])
        let route = try #require(try APIMutationReadback.resolve(input, catalog: catalog, parentID: "subscription"))
        let plan = try APIMutationPlan.create(input: input, account: account, at: now, builder: builder, readback: route)
        let description = try catalog.operationDescription(input.operationID)
        #expect(description[ads: "readback"][ads: "guidance"] == .string(route.guidance))
        let descriptor = try CanonicalJSON.object(from: route)
        #expect(descriptor["guidance"] == nil)
        func fixture(_ key: String, _ value: JSONValue, originalHash: Bool = false) throws -> APIMutationPlan {
            var draft = try CanonicalJSON.object(from: plan.draft), fields = descriptor
            fields[key] = value
            draft["readback"] = .object(fields)
            let hash = originalHash ? plan.planHash : try CanonicalJSON.sha256(of: draft)
            let artifact: JSONValue = ["draft": .object(draft), "planHash": .string(hash)]
            return try JSONDecoder().decode(APIMutationPlan.self, from: CanonicalJSON.data(for: artifact))
        }
        let previous = try fixture("guidance", "Prior synthetic wording")
        try previous.validate(builder: builder)
        #expect(previous.planHash != plan.planHash)
        #expect(try previous.resolvingRuntimeValues(builder: builder) { _ in "" }.requestSHA256 == plan.draft.templateRequestSHA256)
        let recreated = try APIMutationPlan.create(input: input, account: account, at: now, builder: builder, readback: previous.draft.readback)
        #expect(recreated == plan)
        let invalid = try [fixture("guidance", "Changed after sealing", originalHash: true),
                           fixture("parentID", "different", originalHash: true),
                           fixture("kind", "instance"), fixture("method", "POST"),
                           fixture("resourceType", "apps"), fixture("path", "/v1/apps/{id}"), fixture("leaderboardID", "unrelated")]
        for corrupted in invalid {
            for local in [true, false] {
                #expect(throws: OpsError.self) { try corrupted.validate(builder: builder, localRecordOnly: local) }
            }
        }
    }
    @Test("strict pointers replace existing escaped keys and arrays without accepting append or aliases")
    func pointers() throws {
        let input: JSONValue = ["a/b": ["~key": ["old"]]]
        #expect(try APIJSONPointer.value(in: input, at: "/a~1b/~0key/0") == "old")
        let changed = try APIJSONPointer.replacing(in: input, at: "/a~1b/~0key/0", with: "new")
        #expect(try APIJSONPointer.value(in: changed, at: "/a~1b/~0key/0") == "new")
        for pointer in ["bad", "/a~2b", "/a~1b/~0key/00", "/a~1b/~0key/-", "/a~1b/~0key/1"] {
            #expect(throws: OpsError.self) { _ = try APIJSONPointer.value(in: input, at: pointer) }
        }
    }
    @Test("signing asset requests reject private key material before writing a plan",
          arguments: ["RSA", "EC", "ENCRYPTED", "OPENSSH", "DSA"])
    func rejectPrivateKey(_ kind: String) throws {
        let builder = try OfficialAPICatalog.bundled().requestBuilder()
        let input = APIOperationInput(operationID: "alternativeDistributionKeys_createInstance",
            body: ["data": ["type": "alternativeDistributionKeys", "attributes": [
                "publicKey": .string("-----BEGIN " + kind + " PRIVATE KEY-----")]]])
        _ = try builder.prepare(input)
        #expect(throws: OpsError.self) {
            _ = try APIMutationPlan.create(input: input, account: account, at: now, builder: builder)
        }
    }

    @Test("release and deletion gates remain native while ordinary mutations can be planned")
    func protectedRoutes() throws {
        let catalog = try OfficialAPICatalog.bundled()
        for operation in catalog.operations where operation.method != "GET" {
            let route = try OfficialAPIMutationPolicy.route(operationID: operation.operationID, catalog: catalog)
            #expect(["native_workflow_required", "owner_action_required", "exact_plan"].contains(route.kind))
            if ["/v1/buildUploads", "/v1/reviewSubmissions", "/v1/appStoreVersionReleaseRequests"].contains(operation.path)
                || (operation.method == "DELETE" && ["/v1/appAssetLibraryImages/{id}", "/v1/appAssetLibraryVideos/{id}"].contains(operation.path)) {
                #expect(route.kind == "native_workflow_required")
            }
        }
        let webhook = try input(secret: .null)
        #expect(try OfficialAPIMutationPolicy.route(operationID: webhook.operationID, catalog: catalog).kind == "exact_plan")
    }
    @Test("private plan files retain null, reject unknown intent fields and cannot be overwritten")
    func files() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("plan.json"), builder = try OfficialAPICatalog.bundled().requestBuilder()
        let plan = try APIMutationPlan.create(input: input(secret: .null), account: account, at: now, builder: builder)
        try APIMutationFiles.writePlan(plan, builder: builder, to: url)
        #expect(try APIMutationFiles.readPlan(at: url, builder: builder) == plan)
        #expect(throws: OpsError.self) { try APIMutationFiles.writePlan(plan, builder: builder, to: url) }
        var object = try CanonicalJSON.object(from: plan); object["skipGate"] = true
        try SecureLocalFile.publishPrivate(CanonicalJSON.data(for: object), at: url.path, replacingExisting: true)
        #expect(throws: OpsError.self) { _ = try APIMutationFiles.readPlan(at: url, builder: builder) }
    }
    @Test("wrapping an input near 4 MiB stays readable, while an oversized sealed plan is rejected before publication")
    func artifactSize() throws {
        let base = try input(secret: .null), builder = try OfficialAPICatalog.bundled().requestBuilder()
        func payload(_ count: Int) -> APIOperationInput {
            .init(operationID: base.operationID, path: base.path,
                body: ["data": ["type": "webhooks", "id": "hook-1", "attributes": ["name": .string(String(repeating: "a", count: count))]]])
        }
        let overhead = try CanonicalJSON.data(for: payload(0)).count
        let nearLimit = payload(4 * 1024 * 1024 - overhead - 1)
        #expect(try CanonicalJSON.data(for: nearLimit).count < 4 * 1024 * 1024)
        let plan = try APIMutationPlan.create(input: nearLimit, account: account, at: now, builder: builder)
        #expect(try CanonicalJSON.data(for: plan).count > 4 * 1024 * 1024)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("plan.json")
        try APIMutationFiles.writePlan(plan, builder: builder, to: url)
        #expect(try APIMutationFiles.readPlan(at: url, builder: builder) == plan)
        #expect(throws: OpsError.self) { _ = try APIMutationPlan.create(input: payload(APIMutationPlan.maximumArtifactBytes), account: account, at: now, builder: builder) }
    }
}
