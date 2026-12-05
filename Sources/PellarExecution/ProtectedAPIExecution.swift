import PellarASC
import PellarCore
import Foundation

/// Read proofs only; the shared one-dispatch executor performs the write.
public struct ProtectedAPIExecution: Sendable {
    private let transport: any ASCTransporting
    private let catalog: OfficialAPICatalog
    private let policy: any ReleaseProjectPolicyProviding
    private let now: @Sendable () -> Date
    public init(transport: any ASCTransporting, catalog: OfficialAPICatalog,
        projectPolicy: any ReleaseProjectPolicyProviding, now: @escaping @Sendable () -> Date = { Date() }) {
        self.transport = transport; self.catalog = catalog; policy = projectPolicy; self.now = now
    }
    public func prepare(projectID: String, input: APIOperationInput, parentID: String? = nil) async throws -> ProtectedAPIPolicyContext {
        let action = try ProtectedAPIAction(operationID: input.operationID)
        let members = try action.resourceIDs(input: input)
        _ = try catalog.requestBuilder().prepare(input)
        guard (action == .removeDraftReviewItem ? parentID.map(PhasedReleasePolicyContext.validResourceID) == true : parentID == nil),
              action == .createDraftVersion || input.path["id"] != nil else { throw rejected("Only review-item removal requires an exact parent review submission ID.") }
        let id: String
        if action == .createDraftVersion { id = try AppStoreDraftTarget(input: input).appID }
        else if case .string(let value)? = input.path["id"] { id = value }
        else { throw rejected("Missing protected resource ID.") }
        let current = try await policy.currentPolicy(projectID: projectID)
        guard current.projectID == projectID, current.releaseEnabled, let appID = current.ascAppID,
              PhasedReleasePolicyContext.validResourceID(appID) else { throw rejected("Current project policy must enable and identify this exact ASC app.") }
        let reader = try ProtectedAPIReader(transport: transport, catalog: catalog)
        let app = try await reader.one("/v1/apps/{id}", id: appID, type: "apps")
        try require(app["attributes"]?["bundleId"] == .string(current.expectedBundleIdentifier), "ASC app bundle does not match current project policy.")
        switch action {
        case .addGroupTesters:
            let internalGroup = try await group(id, appID: appID, reader: reader, includeBuilds: true)
            for tester in members {
                let value = try await testerExists(tester, reader: reader)
                if internalGroup { try await internalTester(value, appID: appID, reader: reader) }
            }
        case .addTesterGroups:
            let tester = try await testerExists(id, reader: reader)
            var audiences = Set<Bool>()
            for groupID in members {
                let internalGroup = try await group(groupID, appID: appID, reader: reader, includeBuilds: true)
                audiences.insert(internalGroup)
                if internalGroup { try await internalTester(tester, appID: appID, reader: reader) }
            }
            try require(audiences.count == 1, "Do not mix internal and external enrollment in one operation.")
        case .addBuildGroups:
            var audiences = Set<Bool>()
            for groupID in members {
                let internalGroup = try await group(groupID, appID: appID, reader: reader, includeBuilds: false)
                try require(!internalGroup, "The App Store Connect API does not support manual build assignment to internal TestFlight groups.")
                audiences.insert(internalGroup)
                try await eligibleBuild(id, appID: appID, reader: reader, internalAudience: internalGroup)
            }
            try require(audiences.count == 1, "Do not mix internal and external build delivery in one operation.")
        case .addBuildTesters:
            try await eligibleBuild(id, appID: appID, reader: reader)
            for tester in members { _ = try await testerExists(tester, reader: reader) }
        case .addTesterBuilds:
            _ = try await testerExists(id, reader: reader)
            for build in members { try await eligibleBuild(build, appID: appID, reader: reader) }
        case .createDraftVersion:
            let target = try AppStoreDraftTarget(input: input)
            try require(target.appID == appID, "Draft target app must match the registered ASC app.")
            let versions = try await reader.list("/v1/apps/{id}/appStoreVersions", id: appID, type: "appStoreVersions",
                filters: ["filter[platform]": .array([.string(target.platform)])])
            var matching: [[String: JSONValue]] = []
            for version in versions {
                try require(version["attributes"]?["platform"] == .string(target.platform), "Version platform proof is missing or contradicts the requested platform.")
                guard case .string(let number)? = version["attributes"]?["versionString"] else { throw rejected("Existing version number is missing.") }
                let current = version["attributes"]?["appVersionState"], legacy = version["attributes"]?["appStoreState"]
                func normalized(_ value: JSONValue?) -> JSONValue? { value == "READY_FOR_SALE" ? "READY_FOR_DISTRIBUTION" : value }
                try require(current == nil || current == .null || legacy == nil || legacy == .null || normalized(current) == normalized(legacy), "Existing version states conflict.")
                let state = current == nil || current == .null ? legacy : current
                if number == target.marketingVersion {
                    try require(state == "PREPARE_FOR_SUBMISSION", "The exact version already exists outside PREPARE_FOR_SUBMISSION; it will not be recreated or edited.")
                    matching.append(version)
                } else {
                    try require([JSONValue.string("READY_FOR_DISTRIBUTION"), "READY_FOR_SALE", "REPLACED_WITH_NEW_VERSION", "DEVELOPER_REMOVED_FROM_SALE", "REMOVED_FROM_SALE"].contains(state ?? .null), "Another active or unknown-state version exists on this platform; resolve it before creating a draft.")
                    try require(target.marketingVersion.compare(number, options: .numeric) == .orderedDescending, "The requested version must be newer than existing platform versions; Pellar does not allocate or increment version numbers.")
                }
            }
            try require(matching.count <= 1, "The exact version is duplicated; draft identity is ambiguous.")
            if let existing = matching.first, case .string(let versionID)? = existing["id"] {
                throw OpsError(code: .interactionRequired, message: "The exact editable draft already exists; reuse its resource ID without another POST.",
                    details: ["remoteWrites": false, "existingDraftVersionID": .string(versionID), "appID": .string(appID),
                        "marketingVersion": .string(target.marketingVersion), "platform": .string(target.platform)])
            }
        case .deleteDraftVersion:
            let includes = ["app", "appStoreVersionLocalizations", "build", "appStoreVersionPhasedRelease", "gameCenterAppVersion",
                "routingAppCoverage", "appStoreReviewDetail", "appStoreVersionSubmission", "appClipDefaultExperience",
                "appStoreVersionExperiments", "appStoreVersionExperimentsV2", "alternativeDistributionPackage"]
            let version = try await reader.one("/v1/appStoreVersions/{id}", id: id, type: "appStoreVersions", include: includes)
            try require(link(version, "app") == ResourceLink(type: "apps", id: appID), "Draft version app ownership is unproven.")
            try require(try versionState(version) == "PREPARE_FOR_SUBMISSION", "Only an unused draft version can be deleted.")
            for relationship in includes where relationship != "app" {
                try require(emptyRelationship(version, relationship), "Draft deletion requires proven empty relationship: " + relationship)
            }
            let localizations = try await reader.list("/v1/appStoreVersions/{id}/appStoreVersionLocalizations", id: id, type: "appStoreVersionLocalizations")
            try require(localizations.isEmpty, "A populated version cannot use empty-draft deletion.")
        case .deleteEmptyUpload:
            let uploads = try await reader.list("/v1/apps/{id}/buildUploads", id: appID, type: "buildUploads")
            try require(uploads.filter { $0["id"] == .string(id) }.count == 1, "Upload reservation is not proven to belong to this app.")
            let upload = try await reader.one("/v1/buildUploads/{id}", id: id, type: "buildUploads", include: ["build", "assetFile", "assetDescriptionFile", "assetSpiFile"])
            try require(upload["attributes"]?["state"]?["state"] == "AWAITING_UPLOAD"
                && absent(upload["attributes"]?["uploadedDate"]), "Only an unstarted upload reservation can be removed.")
            for key in ["build", "assetFile", "assetDescriptionFile", "assetSpiFile"] {
                try require(emptyRelationship(upload, key), "Upload reservation has a bound build/file or lacks its empty proof.")
            }
            let files = try await reader.list("/v1/buildUploads/{id}/buildUploadFiles", id: id, type: "buildUploadFiles")
            try require(files.isEmpty, "Upload reservation contains files; cancellation remains closed.")
        case .removeDraftReviewItem:
            let parent = parentID!
            let submission = try await reader.one("/v1/reviewSubmissions/{id}", id: parent, type: "reviewSubmissions", include: ["app"])
            try require(link(submission, "app") == ResourceLink(type: "apps", id: appID), "Review submission app ownership is unproven.")
            try require(submission["attributes"]?["state"] == "READY_FOR_REVIEW"
                && absent(submission["attributes"]?["submittedDate"]), "Only a never-submitted draft review can remove items through this lane.")
            let items = try await reader.list("/v1/reviewSubmissions/{id}/items", id: parent, type: "reviewSubmissionItems")
            let matches = items.filter { $0["id"] == .string(id) }
            try require(matches.count == 1 && matches[0]["attributes"]?["state"] == "READY_FOR_REVIEW", "The exact review item is missing, duplicated or no longer editable.")
        case .deleteUnstartedExperiment:
            let experiment = try await reader.one("/v2/appStoreVersionExperiments/{id}", id: id, type: "appStoreVersionExperiments", include: ["app"])
            try require(link(experiment, "app") == ResourceLink(type: "apps", id: appID), "Experiment app ownership is unproven.")
            try require(experiment["attributes"]?["state"] == "PREPARE_FOR_SUBMISSION"
                && absent(experiment["attributes"]?["startDate"]) && absent(experiment["attributes"]?["endDate"]),
                "Only a never-started draft experiment can be deleted.")
            let treatments = try await reader.list("/v2/appStoreVersionExperiments/{id}/appStoreVersionExperimentTreatments", id: id, type: "appStoreVersionExperimentTreatments")
            try require(treatments.isEmpty, "Experiment treatments require a separately established cascade/removal policy; deletion remains closed.")
        case .bindAppClip, .bindAppClipVersion:
            let versionID = action == .bindAppClip ? id : members[0]
            let experienceID = action == .bindAppClip ? members[0] : id
            let version = try await reader.one("/v1/appStoreVersions/{id}", id: versionID, type: "appStoreVersions", include: ["app", "build", "appClipDefaultExperience"])
            try require(link(version, "app") == ResourceLink(type: "apps", id: appID), "App Clip target version belongs to another app or lacks ownership proof.")
            try require(try versionState(version) == "PREPARE_FOR_SUBMISSION" && emptyRelationship(version, "build")
                && emptyRelationship(version, "appClipDefaultExperience"), "Attach App Clip before build binding; replacement/clearing and sealed-release changes remain closed.")
            let experience = try await reader.one("/v1/appClipDefaultExperiences/{id}", id: experienceID, type: "appClipDefaultExperiences", include: ["appClip", "releaseWithAppStoreVersion"])
            try require(emptyRelationship(experience, "releaseWithAppStoreVersion"), "An assigned App Clip experience cannot be rebound by this lane.")
            guard let clipLink = link(experience, "appClip"), clipLink.type == "appClips" else { throw rejected("Default experience App Clip identity is unproven.") }
            let clip = try await reader.one("/v1/appClips/{id}", id: clipLink.id, type: "appClips", include: ["app"])
            try require(link(clip, "app") == ResourceLink(type: "apps", id: appID), "Default experience and version must belong to the same app.")
        }
        let finalPolicy = try await policy.currentPolicy(projectID: projectID)
        try require(finalPolicy == current && finalPolicy.releaseEnabled, "Project policy changed during preparation.")
        let result = ProtectedAPIPolicyContext(projectID: projectID, policySHA256: try current.policySHA256,
            appID: appID, bundleID: current.expectedBundleIdentifier, action: action, input: input,
            parentID: parentID, witnesses: await reader.witnesses, at: now())
        try result.validate(input: input)
        return result
    }
    public func validate(plan: APIMutationPlan) async throws {
        guard case .protectedOperation(let context)? = plan.draft.policyContext, plan.draft.runtimeBindings.isEmpty else {
            throw rejected("A fixed protected context without runtime targets is required.")
        }
        try context.validate(input: plan.draft.input)
        let fresh = try await prepare(projectID: context.projectID, input: context.input, parentID: context.parentID)
        try require(try fresh.factsSHA256 == context.factsSHA256, "Protected operation facts or project policy changed; prepare a new exact plan.")
    }
    private func testerExists(_ id: String, reader: ProtectedAPIReader) async throws -> [String: JSONValue] {
        try await reader.one("/v1/betaTesters/{id}", id: id, type: "betaTesters")
    }
    private func internalTester(_ tester: [String: JSONValue], appID: String, reader: ProtectedAPIReader) async throws {
        guard case .string(let email)? = tester["attributes"]?["email"], email.contains("@"),
              !email.contains(","), email.utf8.count <= 320 else { throw rejected("Internal membership needs a tester email that can identify an exact team user.") }
        let users = try await reader.list("/v1/users", id: appID, type: "users", filters: ["filter[username]": [.string(email)]])
        try require(users.count == 1 && users[0]["attributes"]?["username"] == .string(email), "Internal tester must match exactly one current ASC team user; email aliases are not inferred.")
        let user = users[0]
        guard case .array(let roles)? = user["attributes"]?["roles"], case .string(let userID)? = user["id"] else { throw rejected("Internal tester team roles are unproven.") }
        let eligible: [JSONValue] = ["ACCOUNT_HOLDER", "ADMIN", "APP_MANAGER", "DEVELOPER", "MARKETING"]
        try require(roles.contains(where: { eligible.contains($0) }), "Team user has no eligible internal-testing role.")
        if user["attributes"]?["allAppsVisible"] != true {
            let visible = try await reader.list("/v1/users/{id}/visibleApps", id: userID, type: "apps")
            try require(visible.contains(where: { $0["id"] == .string(appID) }), "Team user is not proven to have access to this app.")
        }
    }
    private func group(_ id: String, appID: String, reader: ProtectedAPIReader, includeBuilds: Bool) async throws -> Bool {
        let value = try await reader.one("/v1/betaGroups/{id}", id: id, type: "betaGroups", include: ["app"])
        try require(link(value, "app") == ResourceLink(type: "apps", id: appID), "Beta group does not belong to this app.")
        guard case .bool(let internalGroup)? = value["attributes"]?["isInternalGroup"] else { throw rejected("Beta group audience is unproven.") }
        try require(internalGroup || value["attributes"]?["hasAccessToAllBuilds"] != true, "External group automatic access is contradictory.")
        if internalGroup {
            try require(value["attributes"]?["hasAccessToAllBuilds"] == true || value["attributes"]?["hasAccessToAllBuilds"] == false,
                "Internal group automatic/manual access must be explicit.")
        }
        await reader.noteScope((internalGroup ? "internal-group/" : "external-group/") + id)
        if includeBuilds {
            // Enrollment reaches the group's eligible builds only, so expired or
            // otherwise ineligible builds are skipped; unproven ones still refuse.
            let builds = try await reader.list("/v1/betaGroups/{id}/builds", id: id, type: "builds")
            var eligible = 0
            for build in builds {
                guard case .string(let buildID)? = build["id"] else { throw rejected("Group build ID is missing.") }
                if listedIneligible(build, internalAudience: internalGroup) { continue }
                if try await buildIneligibility(buildID, appID: appID, reader: reader, internalAudience: internalGroup) == nil { eligible += 1 }
            }
            try require(builds.isEmpty || eligible > 0, "No build in this group is currently eligible for its audience; distribute an eligible build to the group before enrolling testers.")
        }
        return internalGroup
    }
    /// Ownership is not re-read: the group is already proven to belong to the app.
    private func listedIneligible(_ build: [String: JSONValue], internalAudience: Bool) -> Bool {
        let attributes = build["attributes"]
        if attributes?["expired"] == .bool(true) { return true }
        if case .string(let state)? = attributes?["processingState"], state != "VALID" { return true }
        if case .string(let audience)? = attributes?["buildAudienceType"],
           audience != "APP_STORE_ELIGIBLE", !(internalAudience && audience == "INTERNAL_ONLY") { return true }
        return false
    }
    private func eligibleBuild(_ id: String, appID: String, reader: ProtectedAPIReader, internalAudience: Bool = false) async throws {
        if let reason = try await buildIneligibility(id, appID: appID, reader: reader, internalAudience: internalAudience) { throw rejected(reason) }
    }
    /// Nil when the build is proven eligible for the audience; a reason when it
    /// is proven ineligible. Missing or foreign proof throws.
    private func buildIneligibility(_ id: String, appID: String, reader: ProtectedAPIReader, internalAudience: Bool) async throws -> String? {
        let build = try await reader.one("/v1/builds/{id}", id: id, type: "builds", include: ["app"])
        try require(link(build, "app") == ResourceLink(type: "apps", id: appID), "TestFlight build does not belong to this app.")
        guard case .string(let processing)? = build["attributes"]?["processingState"], case .bool(let expired)? = build["attributes"]?["expired"],
              case .string(let audience)? = build["attributes"]?["buildAudienceType"] else {
            throw rejected("TestFlight build state, expiry or audience is missing; eligibility is unproven.")
        }
        guard processing == "VALID", !expired, audience == "APP_STORE_ELIGIBLE" || (internalAudience && audience == "INTERNAL_ONLY") else {
            return "Build must be VALID and unexpired; internal-only binaries cannot reach external groups or individual external testers."
        }
        let detail = try await reader.one("/v1/builds/{id}/buildBetaDetail", id: id, type: "buildBetaDetails", expectedID: nil)
        guard case .string(let state)? = detail["attributes"]?[internalAudience ? "internalBuildState" : "externalBuildState"] else {
            throw rejected("TestFlight beta state for the exact audience is missing; eligibility is unproven.")
        }
        guard state == "READY_FOR_BETA_TESTING" || state == "IN_BETA_TESTING" else {
            return "TestFlight build is not ready for beta testing for this audience (\(state)); finish native processing or beta review first."
        }
        return nil
    }
    private struct ResourceLink: Equatable { let type: String; let id: String }
    private func link(_ resource: [String: JSONValue], _ key: String) -> ResourceLink? {
        guard case .string(let type)? = resource["relationships"]?[key]?["data"]?["type"],
              case .string(let id)? = resource["relationships"]?[key]?["data"]?["id"], PhasedReleasePolicyContext.validResourceID(id) else { return nil }
        return .init(type: type, id: id)
    }
    private func emptyRelationship(_ resource: [String: JSONValue], _ key: String) -> Bool {
        let data = resource["relationships"]?[key]?["data"]
        return data == .null || data == .array([])
    }
    private func absent(_ value: JSONValue?) -> Bool { value == nil || value == .null }
    private func versionState(_ value: [String: JSONValue]) throws -> String {
        let current = value["attributes"]?["appVersionState"], legacy = value["attributes"]?["appStoreState"]
        if let current, let legacy, current != legacy { throw rejected("Current and legacy draft version states conflict.") }
        guard case .string(let state)? = current ?? legacy else { throw rejected("Version state is missing.") }
        return state
    }
    private func require(_ condition: Bool, _ message: String) throws { if !condition { throw rejected(message) } }
    private func rejected(_ message: String) -> OpsError { ProtectedAPIAction.rejected(message) }
}

actor ProtectedAPIReader {
    static let collectionPageLimit = 100
    private let client: OfficialAPIReadClient
    private let catalog: OfficialAPICatalog
    private var resources: [String: [String: JSONValue]] = [:]
    private var collections: [String: [[String: JSONValue]]] = [:]
    private(set) var witnesses: [String: String] = [:]
    init(transport: any ASCTransporting, catalog: OfficialAPICatalog) throws {
        client = .init(transport: transport, builder: try catalog.requestBuilder())
        self.catalog = catalog
    }
    func one(_ path: String, id: String, type: String, include: [String] = [], expectedID: String? = "same") async throws -> [String: JSONValue] {
        let cacheKey = path.replacingOccurrences(of: "{id}", with: id) + "?include=" + include.joined(separator: ",")
        if let cached = resources[cacheKey] { return cached }
        guard resources.count < 1000 else { throw ProtectedAPIAction.rejected("Related resource proof budget exceeded; no mutation was prepared.") }
        let document = try await read(path, id: id, query: include.isEmpty ? [:] : ["include": .array(include.map(JSONValue.string))])
        guard case .object(let data)? = document["data"], data["type"] == .string(type),
              case .string(let resourceID)? = data["id"], PhasedReleasePolicyContext.validResourceID(resourceID),
              expectedID == nil || resourceID == (expectedID == "same" ? id : expectedID) else {
            throw ProtectedAPIAction.rejected("ASC read did not prove the exact resource identity: " + path)
        }
        witnesses[path.replacingOccurrences(of: "{id}", with: id)] = try CanonicalJSON.sha256(of: projection(data))
        resources[cacheKey] = data
        return data
    }
    func list(_ path: String, id: String, type: String, filters: [String: JSONValue] = [:]) async throws -> [[String: JSONValue]] {
        let filterHash = try CanonicalJSON.sha256(of: filters)
        let cacheKey = path.replacingOccurrences(of: "{id}", with: id) + "?filters=" + filterHash
        if let cached = collections[cacheKey] { return cached }
        var cursor: String?, visited = Set<String>(), seenIDs = Set<String>(), values: [[String: JSONValue]] = [], total: Int?
        for page in 1...Self.collectionPageLimit {
            var query = filters; query["limit"] = 200
            if let cursor { query["cursor"] = .string(cursor) }
            let document = try await read(path, id: id, query: query)
            guard case .array(let items)? = document["data"] else { throw ProtectedAPIAction.rejected("Collection data is missing; absence is not proven.") }
            if case .int(let count)? = document["meta"]?["paging"]?["total"] {
                guard count >= 0, total == nil || total == count else { throw ProtectedAPIAction.rejected("Collection total changed during observation.") }
                total = count
            }
            for item in items {
                guard case .object(let data) = item, data["type"] == .string(type),
                      case .string(let resourceID)? = data["id"], PhasedReleasePolicyContext.validResourceID(resourceID),
                      seenIDs.insert(resourceID).inserted else {
                    throw ProtectedAPIAction.rejected("Collection has an invalid type, missing identity or duplicate resource.")
                }
                values.append(data)
            }
            guard values.count <= 1000 else { throw ProtectedAPIAction.rejected("Related collection exceeds the 1,000-resource proof budget; no mutation was prepared.") }
            let next = document["links"]?["next"]
            if next == nil || next == .null { break }
            guard page < Self.collectionPageLimit else {
                throw ProtectedAPIAction.rejected("Collection exceeds the \(Self.collectionPageLimit)-page proof budget; no mutation was prepared.")
            }
            guard case .string(let text)? = next, let url = URLComponents(string: text), url.scheme == "https",
                  url.host == "api.appstoreconnect.apple.com", url.port == nil, url.user == nil, url.password == nil,
                  url.path == path.replacingOccurrences(of: "{id}", with: id),
                  let nextCursor = url.queryItems?.first(where: { $0.name == "cursor" })?.value,
                  !nextCursor.isEmpty, nextCursor.utf8.count <= OpenAPIRequestBuilder.maximumCursorBytes,
                  url.queryItems?.filter({ $0.name == "cursor" }).count == 1, visited.insert(nextCursor).inserted else {
                throw ProtectedAPIAction.rejected("Collection pagination cannot be proven on the same official resource.")
            }
            cursor = nextCursor
        }
        guard total == nil || total == values.count else { throw ProtectedAPIAction.rejected("Collection is incomplete; its empty/cascade proof is unavailable.") }
        let sorted = values.sorted { String(describing: $0["id"]) < String(describing: $1["id"]) }
        witnesses[cacheKey] = try CanonicalJSON.sha256(of: sorted.map(projection))
        collections[cacheKey] = sorted
        return sorted
    }
    func noteScope(_ scope: String) { witnesses["scope:" + scope] = String(repeating: "0", count: 64) }
    private func read(_ path: String, id: String, query: [String: JSONValue]) async throws -> [String: JSONValue] {
        guard let op = catalog.operations.first(where: { $0.method == "GET" && $0.path == path }) else {
            throw ProtectedAPIAction.rejected("The pinned official specification has no required read proof: " + path)
        }
        let parameters: [String: JSONValue] = path.contains("{id}") ? ["id": .string(id)] : [:]
        let response = try await client.read(.init(operationID: op.operationID, path: parameters, query: query)).response
        guard case .object(let value) = try JSONDecoder().decode(JSONValue.self, from: response.body) else {
            throw ProtectedAPIAction.rejected("ASC returned no structured proof.")
        }
        return value
    }
    private func projection(_ data: [String: JSONValue]) -> JSONValue {
        let names: Set<String> = ["bundleId", "name", "isInternalGroup", "hasAccessToAllBuilds", "version", "processingState", "expired",
            "buildAudienceType", "externalBuildState", "internalBuildState", "state", "appVersionState", "appStoreState", "platform", "versionString",
            "roles", "allAppsVisible", "createdDate", "uploadedDate", "submittedDate", "startDate", "endDate", "action", "cfBundleVersion", "cfBundleShortVersionString"]
        var attributes: [String: JSONValue] = [:], relationships: [String: JSONValue] = [:]
        if case .object(let raw)? = data["attributes"] {
            for (key, value) in raw where names.contains(key) {
                if key == "state", case .object(let state) = value { attributes[key] = state["state"] ?? .null }
                else { attributes[key] = value }
            }
        }
        if case .object(let raw)? = data["relationships"] {
            for (key, value) in raw { if let linkage = value["data"] { relationships[key] = linkage } }
        }
        return ["id": data["id"] ?? .null, "type": data["type"] ?? .null,
            "attributes": .object(attributes), "relationships": .object(relationships)]
    }
}

private extension JSONValue {
    subscript(_ key: String) -> JSONValue? {
        guard case .object(let object) = self else { return nil }
        return object[key]
    }
}
