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
        guard (action == .removeDraftReviewItem ? parentID.map(PhasedReleasePolicyContext.validResourceID) == true : parentID == nil)
        else { throw rejected("Only review-item removal requires an exact parent review submission ID.") }
        let id: String
        if action == .createDraftVersion { id = try AppStoreDraftTarget(input: input).appID }
        else if action == .createInternalTester { id = members[0] }
        else if case .string(let value)? = input.path["id"] { id = value }
        else { throw rejected("Missing protected resource ID.") }
        let current = try await policy.currentPolicy(projectID: projectID)
        guard current.projectID == projectID, current.releaseEnabled, let appID = current.ascAppID,
              PhasedReleasePolicyContext.validResourceID(appID) else { throw rejected("Current project policy must enable and identify this exact ASC app.") }
        let reader = try ProtectedAPIReader(transport: transport, catalog: catalog, requirePageEvidence: action == .addBuildGroups)
        let app = try await reader.one("/v1/apps/{id}", id: appID, type: "apps")
        try require(app["attributes"]?["bundleId"] == .string(current.expectedBundleIdentifier), "ASC app bundle does not match current project policy.")
        switch action {
        case .createInternalTester:
            let invitation = try InternalTesterInvitation(input: input)
            try require(try await group(id, appID: appID, reader: reader, includeBuilds: true),
                "First enrollment is available only for an internal TestFlight group.")
            try await internalEnrollment(email: invitation.email, testerID: nil, groupID: id, appID: appID, reader: reader)
        case .addGroupTesters:
            let internalGroup = try await group(id, appID: appID, reader: reader, includeBuilds: true)
            for tester in members {
                let value = try await testerExists(tester, reader: reader)
                if internalGroup { try await internalTester(value, groupID: id, appID: appID, reader: reader) }
            }
        case .addTesterGroups:
            let tester = try await testerExists(id, reader: reader)
            var audiences = Set<Bool>()
            for groupID in members {
                let internalGroup = try await group(groupID, appID: appID, reader: reader, includeBuilds: true)
                audiences.insert(internalGroup)
                if internalGroup { try await internalTester(tester, groupID: groupID, appID: appID, reader: reader) }
            }
            try require(audiences.count == 1, "Do not mix internal and external enrollment in one operation.")
        case .addBuildGroups:
            var audiences = Set<Bool>()
            for groupID in members {
                let internalGroup = try await group(groupID, appID: appID, reader: reader, includeBuilds: false)
                audiences.insert(internalGroup)
                try await eligibleBuild(id, appID: appID, reader: reader, internalAudience: internalGroup)
                try require(try await reader.containsBuild(id, groupID: groupID) == false,
                            "The group already includes this build. Select only missing assignments.")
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
    private func internalTester(_ tester: [String: JSONValue], groupID: String, appID: String, reader: ProtectedAPIReader) async throws {
        guard case .string(let id)? = tester["id"], case .string(let email)? = tester["attributes"]?["email"],
              InternalTesterInvitation.validEmail(email) else { throw rejected("Internal membership needs a tester email that can identify an exact team user.") }
        try await internalEnrollment(email: email, testerID: id, groupID: groupID, appID: appID, reader: reader)
    }
    private func internalEnrollment(email: String, testerID: String?, groupID: String, appID: String, reader: ProtectedAPIReader) async throws {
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
        let existing = try await reader.testerID(appID: appID, email: email)
        if let testerID {
            try require(existing == testerID, "The selected tester does not match this app and team email.")
        }
        let enrolled = try await reader.isMember(groupID: groupID, email: email, testerID: existing)
        if let existing, enrolled || testerID == nil {
            var details: [String: JSONValue] = ["remoteWrites": false, "existingTesterID": .string(existing),
                "groupID": .string(groupID), "appID": .string(appID)]
            if testerID == nil { details["alreadyEnrolled"] = .bool(enrolled) }
            throw OpsError(code: .interactionRequired, message: enrolled
                ? "Tester \(existing) is already enrolled in group \(groupID)."
                : "This app already has tester \(existing). Prepare \(ProtectedAPIAction.addGroupTesters.operationID) with separate consent.",
                details: details)
        }
        try await reader.noteInternalTester(testerID, email: email, userID: userID)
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
        if includeBuilds {
            try await reader.noteGroup(id, internalGroup: internalGroup, attributes: value["attributes"])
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
        } else {
            try require(value["attributes"]?["hasAccessToAllBuilds"] != true,
                        "Automatic internal access is observed without a manual assignment.")
            await reader.noteAssignmentGroup(id, internalGroup: internalGroup)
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
    private var resourceWitnesses: [String: String] = [:]
    // Internal invitations cover future eligible builds. Only the selected identities and access are sealed.
    private var internalEnrollment: [String: String] = [:]
    var witnesses: [String: String] { internalEnrollment.isEmpty ? resourceWitnesses : internalEnrollment }
    private let requirePageEvidence: Bool
    init(transport: any ASCTransporting, catalog: OfficialAPICatalog, requirePageEvidence: Bool = false) throws {
        self.requirePageEvidence = requirePageEvidence
        client = .init(transport: transport, builder: try catalog.requestBuilder())
        self.catalog = catalog
    }
    func testerID(appID: String, email: String) async throws -> String? {
        let matches = try await list("/v1/betaTesters", id: appID, type: "betaTesters",
            filters: ["filter[apps]": [.string(appID)], "filter[email]": [.string(email)]])
        guard !matches.isEmpty else { return nil }
        guard matches.count == 1, matches[0]["attributes"]?["email"] == .string(email),
              case .string(let id)? = matches[0]["id"] else {
            throw ProtectedAPIAction.rejected("The app and email must identify a single exact tester. Do not select the first result.")
        }
        let apps = try await list("/v1/betaTesters/{id}/apps", id: id, type: "apps")
        guard apps.contains(where: { $0["id"] == .string(appID) }) else {
            throw ProtectedAPIAction.rejected("The tester's app list does not confirm the selected app.")
        }
        return id
    }
    func isMember(groupID: String, email: String, testerID: String?) async throws -> Bool {
        let members = try await list("/v1/betaGroups/{id}/betaTesters", id: groupID, type: "betaTesters")
        if testerID == nil {
            for member in members {
                guard case .string(let value)? = member["attributes"]?["email"], InternalTesterInvitation.validEmail(value) else {
                    throw ProtectedAPIAction.rejected("An internal group member has no verifiable email. First enrollment cannot prove absence.")
                }
            }
        }
        let matches = members.filter { $0["attributes"]?["email"] == .string(email) || $0["id"] == testerID.map(JSONValue.string) }
        guard !matches.isEmpty else { return false }
        guard let testerID, matches.count == 1, matches[0]["id"] == .string(testerID),
              matches[0]["attributes"]?["email"] == .string(email) else {
            throw ProtectedAPIAction.rejected("Group membership conflicts with the tester identity for this app and email.")
        }
        return true
    }
    func confirmedMissing(_ path: String, id: String) async throws -> Bool {
        guard path.hasSuffix("/{id}"), PhasedReleasePolicyContext.validResourceID(id),
              let op = catalog.operations.first(where: { $0.method == "GET" && $0.path == path }) else { return false }
        return try await client.confirmedMissing(.init(operationID: op.operationID, path: ["id": .string(id)]))
    }
    func one(_ path: String, id: String, type: String, include: [String] = [], expectedID: String? = "same") async throws -> [String: JSONValue] {
        let cacheKey = path.replacingOccurrences(of: "{id}", with: id) + "?include=" + include.joined(separator: ",")
        if let cached = resources[cacheKey] { return cached }
        guard resources.count < 1000 else { throw ProtectedAPIAction.rejected("Related resource proof budget exceeded.") }
        let document = try await read(path, id: id, query: include.isEmpty ? [:] : ["include": .array(include.map(JSONValue.string))])
        guard case .object(let data)? = document["data"], data["type"] == .string(type),
              case .string(let resourceID)? = data["id"], PhasedReleasePolicyContext.validResourceID(resourceID),
              expectedID == nil || resourceID == (expectedID == "same" ? id : expectedID) else {
            throw ProtectedAPIAction.rejected("ASC read did not prove the exact resource identity: " + path)
        }
        resourceWitnesses[path.replacingOccurrences(of: "{id}", with: id)] = try CanonicalJSON.sha256(of: projection(data))
        resources[cacheKey] = data
        return data
    }
    private func pageCursor(_ link: JSONValue, path: String, filters: [String: JSONValue]) throws -> String? {
        guard case .string(let text) = link, let url = URLComponents(string: text), url.scheme == "https",
              url.host == "api.appstoreconnect.apple.com", url.port == nil, url.user == nil, url.password == nil,
              url.fragment == nil, url.path == path else {
            throw ProtectedAPIAction.rejected("Collection link does not identify the expected official resource.")
        }
        let items = url.queryItems ?? []
        if requirePageEvidence {
            var names = Set<String>()
            for item in items where item.name.hasPrefix("filter[") || item.name.hasPrefix("exists[") {
                let value: String
                switch filters[item.name] {
                case .array(let entries)?:
                    value = try entries.map { entry in
                        guard case .string(let text) = entry else { throw ProtectedAPIAction.rejected("Invalid collection filter.") }
                        return text
                    }.joined(separator: ",")
                case .string(let text)?: value = text
                case .bool(let flag)?: value = String(flag)
                default: throw ProtectedAPIAction.rejected("Collection link introduces an unexpected filter.")
                }
                guard names.insert(item.name).inserted, item.value == value else {
                    throw ProtectedAPIAction.rejected("Collection link changes the requested filter.")
                }
            }
        }
        let cursors = items.filter { $0.name == "cursor" }
        if cursors.isEmpty { return nil }
        guard cursors.count == 1, let value = cursors.first?.value, !value.isEmpty,
              value.utf8.count <= OpenAPIRequestBuilder.maximumCursorBytes else {
            throw ProtectedAPIAction.rejected("Collection cursor is missing or ambiguous.")
        }
        return value
    }
    func list(_ path: String, id: String, type: String, filters: [String: JSONValue] = [:], preserveOrder: Bool = false) async throws -> [[String: JSONValue]] {
        let filterHash = try CanonicalJSON.sha256(of: filters)
        let cacheKey = path.replacingOccurrences(of: "{id}", with: id) + "?filters=" + filterHash + (preserveOrder ? "&ordered" : "")
        if let cached = collections[cacheKey] { return cached }
        let resourcePath = path.replacingOccurrences(of: "{id}", with: id)
        var cursor: String?, visited = Set<String>(), seenIDs = Set<String>(), values: [[String: JSONValue]] = [], total: Int?
        for page in 1...Self.collectionPageLimit {
            var query = filters; query["limit"] = 200
            if let cursor { query["cursor"] = .string(cursor) }
            let document = try await read(path, id: id, query: query)
            guard case .array(let items)? = document["data"] else { throw ProtectedAPIAction.rejected("Collection data is missing; absence is not proven.") }
            if case .int(let count)? = document["meta"]?["paging"]?["total"] {
                guard count >= 0, total == nil || total == count else { throw ProtectedAPIAction.rejected("Collection total changed during observation.") }
                total = count
            } else if requirePageEvidence && document["links"]?["self"] == nil {
                throw ProtectedAPIAction.rejected("Missing pagination evidence for " + path)
            }
            if requirePageEvidence, let link = document["links"]?["self"],
               try pageCursor(link, path: resourcePath, filters: filters) != cursor {
                throw ProtectedAPIAction.rejected("Collection page does not match the requested cursor.")
            }
            for item in items {
                guard case .object(let data) = item, data["type"] == .string(type),
                      case .string(let resourceID)? = data["id"], PhasedReleasePolicyContext.validResourceID(resourceID),
                      seenIDs.insert(resourceID).inserted else {
                    throw ProtectedAPIAction.rejected("Collection has an invalid type, missing identity or duplicate resource.")
                }
                values.append(data)
            }
            guard values.count <= 1000 else { throw ProtectedAPIAction.rejected("Related collection exceeds the 1,000-resource proof budget.") }
            let next = document["links"]?["next"]
            if next == nil || next == .null { break }
            guard page < Self.collectionPageLimit else {
                throw ProtectedAPIAction.rejected("Collection exceeds the \(Self.collectionPageLimit)-page proof budget.")
            }
            let declared = document["meta"]?["paging"]?["nextCursor"] ?? .null
            guard let next, let nextCursor = try pageCursor(next, path: resourcePath, filters: filters),
                  declared == .null || declared == .string(nextCursor), visited.insert(nextCursor).inserted else {
                throw ProtectedAPIAction.rejected("Collection pagination is inconsistent or repeated.")
            }
            cursor = nextCursor
        }
        guard total == nil || total == values.count else { throw ProtectedAPIAction.rejected("Collection is incomplete; its empty/cascade proof is unavailable.") }
        let sorted = preserveOrder ? values : values.sorted { String(describing: $0["id"]) < String(describing: $1["id"]) }
        resourceWitnesses[cacheKey] = try CanonicalJSON.sha256(of: sorted.map(projection))
        collections[cacheKey] = sorted
        return sorted
    }
    func noteGroup(_ id: String, internalGroup: Bool, attributes: JSONValue?) throws {
        let key = ProtectedAPIPolicyContext.groupScopeKey(id, internalGroup: internalGroup)
        if internalGroup {
            internalEnrollment[key] = try CanonicalJSON.sha256(of: ["name": attributes?["name"] ?? .null,
                "hasAccessToAllBuilds": attributes?["hasAccessToAllBuilds"] ?? .null])
        } else {
            resourceWitnesses[key] = String(repeating: "0", count: 64)
        }
    }
    func noteAssignmentGroup(_ id: String, internalGroup: Bool) {
        resourceWitnesses[ProtectedAPIPolicyContext.groupScopeKey(id, internalGroup: internalGroup)] = String(repeating: "0", count: 64)
    }
    func containsBuild(_ buildID: String, groupID: String) async throws -> Bool {
        let matches = try await list("/v1/builds", id: buildID, type: "builds",
            filters: ["filter[id]": [.string(buildID)], "filter[betaGroups]": [.string(groupID)]])
        guard !matches.isEmpty else { return false }
        guard matches.count == 1, matches[0]["id"] == .string(buildID) else {
            throw ProtectedAPIAction.rejected("The build and group filters returned a different or ambiguous build.")
        }
        return true
    }
    func hasAssignedBuild(_ context: ProtectedAPIPolicyContext) async throws -> Bool {
        guard context.action == .addBuildGroups, case .string(let buildID)? = context.input.path["id"] else { return false }
        let app = try await one("/v1/apps/{id}", id: context.appID, type: "apps")
        let build = try await one("/v1/builds/{id}", id: buildID, type: "builds", include: ["app"])
        guard app["attributes"]?["bundleId"] == .string(context.bundleID),
              build["relationships"]?["app"]?["data"]?.resourceID(ofType: "apps") == context.appID,
              build["attributes"]?["processingState"] == "VALID", build["attributes"]?["expired"] == false,
              case .string(let audience)? = build["attributes"]?["buildAudienceType"] else { return false }
        var audiences = Set<Bool>()
        for id in try context.action.resourceIDs(input: context.input) {
            let group = try await one("/v1/betaGroups/{id}", id: id, type: "betaGroups", include: ["app"])
            guard group["relationships"]?["app"]?["data"]?.resourceID(ofType: "apps") == context.appID,
                  case .bool(let internalGroup)? = group["attributes"]?["isInternalGroup"],
                  context.witnesses[ProtectedAPIPolicyContext.groupScopeKey(id, internalGroup: internalGroup)] != nil,
                  group["attributes"]?["hasAccessToAllBuilds"] == false ||
                    (!internalGroup && (group["attributes"]?["hasAccessToAllBuilds"] ?? .null) == .null),
                  try await containsBuild(buildID, groupID: id) else { return false }
            audiences.insert(internalGroup)
        }
        guard audiences.count == 1, let internalGroup = audiences.first,
              audience == "APP_STORE_ELIGIBLE" || (internalGroup && audience == "INTERNAL_ONLY") else { return false }
        let detail = try await one("/v1/builds/{id}/buildBetaDetail", id: buildID, type: "buildBetaDetails", expectedID: nil)
        if let link = detail["relationships"]?["build"]?["data"], link.resourceID(ofType: "builds") != buildID { return false }
        let state = detail["attributes"]?[internalGroup ? "internalBuildState" : "externalBuildState"]
        return state == "READY_FOR_BETA_TESTING" || state == "IN_BETA_TESTING"
    }
    func noteInternalTester(_ id: String?, email: String, userID: String) throws {
        let emailHash = try CanonicalJSON.sha256(of: email)
        internalEnrollment["team-user/" + emailHash] = try CanonicalJSON.sha256(of: userID)
        if let id { internalEnrollment[ProtectedAPIPolicyContext.internalTesterKey(id)] = emailHash }
    }
    func enrolledTesters(_ context: ProtectedAPIPolicyContext) async throws -> [String]? {
        let input = context.input
        let groups: [String], testers: [String: String]
        if context.action == .createInternalTester {
            let invitation = try InternalTesterInvitation(input: input)
            guard let id = try await testerID(appID: context.appID, email: invitation.email) else { return nil }
            testers = [id: invitation.email]
            groups = [invitation.groupID]
        } else {
            guard case .string(let id)? = input.path["id"] else { return nil }
            let members = try context.action.resourceIDs(input: input)
            groups = context.action == .addGroupTesters ? [id] : members
            var emails: [String: String] = [:]
            for tester in context.action == .addGroupTesters ? members : [id] {
                let row = try await one("/v1/betaTesters/{id}", id: tester, type: "betaTesters")
                guard case .string(let email)? = row["attributes"]?["email"], InternalTesterInvitation.validEmail(email),
                      context.witnesses[ProtectedAPIPolicyContext.internalTesterKey(tester)] == (try CanonicalJSON.sha256(of: email)) else {
                    throw ProtectedAPIAction.rejected("The tester email does not match the approved enrollment.")
                }
                guard let current = try await testerID(appID: context.appID, email: email) else { return nil }
                guard current == tester else { throw ProtectedAPIAction.rejected("The app and email identify a different tester.") }
                emails[tester] = email
            }
            testers = emails
        }
        for groupID in groups {
            let group = try await one("/v1/betaGroups/{id}", id: groupID, type: "betaGroups", include: ["app"])
            guard group["attributes"]?["isInternalGroup"] == true,
                  group["relationships"]?["app"]?["data"]?["type"] == "apps",
                  group["relationships"]?["app"]?["data"]?["id"] == .string(context.appID) else {
                throw ProtectedAPIAction.rejected("Cannot verify the internal group on the selected app.")
            }
            for (id, email) in testers {
                guard try await isMember(groupID: groupID, email: email, testerID: id) else { return nil }
            }
        }
        return testers.keys.sorted()
    }
    func supportedIncludes(_ path: String, id: String, relationships: JSONValue?) throws -> [String] {
        guard case .object(let links)? = relationships,
              let op = catalog.operations.first(where: { $0.path == path && $0.method == "GET" }) else { return [] }
        let builder = try catalog.requestBuilder()
        return links.keys.sorted().filter { name in
            guard case .object? = links[name]?["data"], !hasRead(path + "/relationships/" + name) else { return false }
            return (try? builder.prepare(.init(operationID: op.operationID, path: ["id": .string(id)],
                query: ["include": [.string(name)]]))) != nil
        }
    }
    func reverseCollection(parentType: String, childType: String) -> String? {
        let candidates = catalog.operations.filter {
            $0.method == "GET" && !$0.deprecated && $0.resource == parentType &&
                ($0.path.hasSuffix("/" + parentType + "/{id}/" + childType) ||
                 $0.path.hasSuffix("/" + parentType + "/{id}/" + childType + "V2"))
        }
        return candidates.count == 1 ? candidates.first?.path : nil
    }
    func hasRead(_ path: String) -> Bool {
        catalog.operations.contains { $0.method == "GET" && !$0.deprecated && $0.path == path }
    }
    func read(_ path: String, id: String, query: [String: JSONValue]) async throws -> [String: JSONValue] {
        guard let op = catalog.operations.first(where: { $0.method == "GET" && $0.path == path }) else {
            throw ProtectedAPIAction.rejected("The pinned official specification has no required read proof: " + path)
        }
        let parameters: [String: JSONValue] = path.contains("{id}") ? ["id": .string(id)] : [:]
        let response: ASCResponse
        do {
            response = try await client.read(.init(operationID: op.operationID, path: parameters, query: query)).response
        } catch where query["filter[email]"] != nil || query["filter[username]"] != nil {
            // Network errors can repeat the full URL, including the invitation address.
            let failure = error as? OpsError
            if let failure, failure.code != .transportError || failure.details?["httpStatus"] != nil { throw failure }
            var details: [String: JSONValue] = ["operationID": .string(op.operationID)]
            if case .int(let code)? = failure?.details?["urlErrorCode"] { details["urlErrorCode"] = .int(code) }
            throw OpsError(code: .transportError, message: "Identity lookup failed. Check the network connection.", details: details)
        }
        guard case .object(let value)? = try? JSONDecoder().decode(JSONValue.self, from: response.body) else {
            throw ProtectedAPIAction.rejected("ASC returned no structured proof.")
        }
        if requirePageEvidence || path.hasSuffix("/betaTesters") || path.hasPrefix("/v1/subscription") ||
            path.hasPrefix("/v1/appPriceSchedules/") || path.hasSuffix("/appPriceSchedule") ||
            path.hasPrefix("/v1/inAppPurchase") || path.hasPrefix("/v2/inAppPurchases/") {
            let paging = value["meta"]?["paging"]
            guard response.statusCode != 206, value["errors"] == nil,
                  case .int = paging?["total"] ?? .int(0),
                  (paging?["nextCursor"] ?? .null) == .null || (value["links"]?["next"] ?? .null) != .null else {
                throw ProtectedAPIAction.rejected("ASC returned incomplete evidence for " + path)
            }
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

extension JSONValue {
    subscript(_ key: String) -> JSONValue? {
        guard case .object(let object) = self else { return nil }
        return object[key]
    }

    func resourceID(ofType type: String) -> String? {
        guard self["type"] == .string(type), case .string(let id)? = self["id"], !id.isEmpty else { return nil }
        return id
    }

    func resourceIDs(ofType type: String) -> Set<String>? {
        guard case .array(let rows) = self else { return nil }
        let ids = Set(rows.compactMap { $0.resourceID(ofType: type) })
        return ids.count == rows.count ? ids : nil
    }
}
