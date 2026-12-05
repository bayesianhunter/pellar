import Foundation
import PellarASC
import PellarCore

public struct PPOPromotionExecution: Sendable {
    private let transport: any ASCTransporting
    private let catalog: OfficialAPICatalog
    private let policy: any ReleaseProjectPolicyProviding
    private let now: @Sendable () -> Date
    public init(transport: any ASCTransporting, catalog: OfficialAPICatalog,
                projectPolicy: any ReleaseProjectPolicyProviding, now: @escaping @Sendable () -> Date = { Date() }) {
        self.transport = transport; self.catalog = catalog; policy = projectPolicy; self.now = now
    }

    public func prepare(projectID: String, experimentID: String, treatmentID: String, versionID: String) async throws -> PPOPromotionSnapshot {
        guard [projectID, experimentID, treatmentID, versionID].allSatisfy(PhasedReleasePolicyContext.validResourceID) else {
            throw blocked("Select exact project, experiment, treatment and version IDs.")
        }
        let current = try await policy.currentPolicy(projectID: projectID)
        guard current.projectID == projectID, current.releaseEnabled, let appID = current.ascAppID else {
            throw blocked("Promotion requires an enabled project and its exact registered ASC app.")
        }
        let client = ASCClient(transport: PPOPromotionReadTransport(base: transport), now: now)
        let reader = try ProtectedAPIReader(transport: transport, catalog: catalog)
        let app = try await reader.one("/v1/apps/{id}", id: appID, type: "apps")
        guard case .object(let appAttributes)? = app["attributes"], appAttributes["bundleId"] == .string(current.expectedBundleIdentifier) else {
            throw blocked("The selected ASC app does not match the current project bundle identity.")
        }
        let experiment = try await client.experimentV2(id: experimentID)
        let version = try await client.assetLibraryVersion(id: versionID)
        guard experiment.id == experimentID, experiment.type == "appStoreVersionExperiments", experiment.relationshipID("app") == appID,
              version.id == versionID, version.type == "appStoreVersions", version.relationshipID("app") == appID,
              let experimentPlatform = experiment.attribute("platform"), let experimentState = experiment.attribute("state"),
              let versionPlatform = version.attribute("platform") else { throw blocked("Promotion parent ownership or platform is unproven.") }
        let treatments = try await complete { cursor in try await client.listExperimentTreatments(experimentID: experimentID, cursor: cursor) }
        guard treatments.allSatisfy({ $0.type == "appStoreVersionExperimentTreatments" && $0.relationshipID("appStoreVersionExperimentV2") == experimentID }) else {
            throw blocked("Treatment collection ownership is unproven.")
        }
        let target = try await media(client: client, parentID: versionID, treatment: false)
        let source = try await media(client: client, parentID: treatmentID, treatment: true)
        // Partial locale/group inheritance is not inferred from an API accepting a POST.
        guard Set(target.keys) == Set(source.keys), !source.isEmpty else {
            throw blocked("Promotion currently requires matching complete source and target locale/media groups; inheritance effects are unproven.")
        }
        let effects = try source.keys.sorted().map { key -> PPOPromotionMediaEffect in
            guard let before = target[key], let after = source[key] else { throw blocked("A promotion media group is missing.") }
            return .init(locale: after.locale, displayGroup: after.displayGroup, kind: after.kind,
                         baseline: before.replacement, replacement: after.replacement)
        }
        let result = PPOPromotionSnapshot(projectID: projectID, policySHA256: try current.policySHA256,
            bundleID: current.expectedBundleIdentifier, appID: appID,
            experiment: .init(id: experimentID, appID: appID, platform: experimentPlatform, state: experimentState,
                              startDate: experiment.attribute("startDate"), endDate: experiment.attribute("endDate"),
                              treatments: treatments.sorted { $0.id < $1.id }.map { .init(id: $0.id, experimentID: experimentID, promotedDate: $0.attribute("promotedDate")) }),
            treatmentID: treatmentID, version: .init(id: versionID, appID: appID, platform: versionPlatform, state: try versionState(version)),
            mediaEffects: effects, observedAt: ISO8601DateFormatter().string(from: now()))
        try result.validate()
        guard try await policy.currentPolicy(projectID: projectID) == current else { throw blocked("Project policy changed during promotion preparation.") }
        return result
    }

    public func validate(plan: APIMutationPlan) async throws {
        guard case .ppoPromotion(let sealed)? = plan.draft.policyContext,
              plan.draft.input == (try sealed.operationInput()) else { throw blocked("Promotion requires its exact native policy context.") }
        let fresh = try await prepare(projectID: sealed.projectID, experimentID: sealed.experiment.id,
                                      treatmentID: sealed.treatmentID, versionID: sealed.version.id)
        guard try fresh.factsSHA256 == sealed.factsSHA256 else { throw blocked("Promotion ownership, lifecycle or media effects changed; prepare and confirm a new exact plan.") }
    }

    public func observe(plan: APIMutationPlan, journal: APIMutationJournal) async throws -> [String: JSONValue] {
        guard case .ppoPromotion(let sealed)? = plan.draft.policyContext else { throw blocked("This is not a promotion plan.") }
        try sealed.validate()
        let client = ASCClient(transport: PPOPromotionReadTransport(base: transport), now: now)
        let experiment = try await client.experimentV2(id: sealed.experiment.id)
        let treatment = try await client.experimentTreatment(id: sealed.treatmentID)
        let version = try await client.assetLibraryVersion(id: sealed.version.id)
        guard experiment.id == sealed.experiment.id, experiment.type == "appStoreVersionExperiments",
              experiment.relationshipID("app") == sealed.appID,
              treatment.id == sealed.treatmentID, treatment.type == "appStoreVersionExperimentTreatments",
              treatment.relationshipID("appStoreVersionExperimentV2") == sealed.experiment.id,
              version.id == sealed.version.id, version.type == "appStoreVersions", version.relationshipID("app") == sealed.appID,
              version.attribute("platform") == sealed.version.platform, experiment.attribute("platform") == sealed.experiment.platform else {
            throw blocked("Promotion readback does not prove the original exact identities.")
        }
        let observed = try await media(client: client, parentID: sealed.version.id, treatment: false)
        let expected = Dictionary(uniqueKeysWithValues: sealed.mediaEffects.map { ($0.key, $0) })
        let matches = Set(observed.keys) == Set(expected.keys) && observed.allSatisfy { key, value in value.replacement == expected[key]?.replacement }
        let date = treatment.attribute("promotedDate")
        let isPromoted = date.map { value in
            let formatter = ISO8601DateFormatter()
            if formatter.date(from: value) != nil { return true }
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return formatter.date(from: value) != nil
        } ?? false
        let matched = isPromoted && matches
        return ["state": .string(matched ? "effects_observed" : "pending_or_changed"),
                "treatmentID": .string(sealed.treatmentID), "versionID": .string(sealed.version.id),
                "promotedDate": date.map(JSONValue.string) ?? .null, "mediaMatch": .bool(matches),
                "experimentState": experiment.attribute("state").map(JSONValue.string) ?? .null,
                "attribution": .string(journal.status == "http_succeeded" && matched ? "http_acknowledged_and_effects_observed" : "not_verified"),
                "customerVisibility": "not_verified", "defaultIconChanged": false, "automaticReplayAllowed": false]
    }

    private func media(client: ASCClient, parentID: String, treatment: Bool) async throws -> [String: PPOPromotionMediaEffect] {
        let locales: [ASCAssetLibraryResource]
        if treatment { locales = try await complete { cursor in try await client.listExperimentTreatmentLocalizations(treatmentID: parentID, cursor: cursor) } }
        else { locales = try await complete { cursor in try await client.promotionVersionLocalizations(versionID: parentID, cursor: cursor) } }
        guard !locales.isEmpty else { throw blocked("Promotion needs complete localized media.") }
        var result: [String: PPOPromotionMediaEffect] = [:], seenLocales = Set<String>()
        let feature = treatment ? AssetLibraryParent.experimentTreatmentLocalization.feature : AssetLibraryParent.appStoreVersionLocalization.feature
        let relation = treatment ? "appStoreVersionExperimentTreatment" : "appStoreVersion"
        let type = treatment ? "appStoreVersionExperimentTreatmentLocalizations" : "appStoreVersionLocalizations"
        for localization in locales {
            guard localization.type == type, localization.relationshipID(relation) == parentID,
                  let locale = localization.attribute("locale"), seenLocales.insert(locale).inserted else { throw blocked("Localization ownership or locale uniqueness is unproven.") }
            let placements = try await complete { cursor in
                try await client.listAssetLibraryTargetPlacements(localizationID: localization.id, feature: feature, limit: 200, cursor: cursor)
            }
            var libraryGroups: [String: [PPOPromotionMediaIdentity]] = [:], libraryKinds: [String: PPOPromotionMediaEffect.Kind] = [:]
            for row in placements {
                let kind: PPOPromotionMediaEffect.Kind
                switch row.attribute("placementType") {
                case "APP_SCREENSHOT": kind = .screenshot
                case "APP_PREVIEW": kind = .preview
                default: throw blocked("Promotion contains unsupported placement effects; no unrelated placement is ignored.")
                }
                let parentRelation = treatment ? "appStoreVersionExperimentTreatmentLocalization" : "appStoreVersionLocalization"
                guard row.type == "appAssetLibraryPlacements", row.relationshipID(parentRelation) == localization.id,
                      AssetLibraryExecution.placementReady(row), let group = row.attribute("placementGroup"),
                      let assetID = row.relationshipID(kind == .screenshot ? "image" : "video"),
                      row.relationshipID(kind == .screenshot ? "video" : "image") == nil else { throw blocked("Placement processing or parent/media identity is unproven.") }
                let media = try await client.getAssetLibraryMedia(id: assetID, mediaType: kind == .screenshot ? "IMAGE" : "VIDEO")
                guard media.id == assetID, media.type == (kind == .screenshot ? "appAssetLibraryImages" : "appAssetLibraryVideos"),
                      AssetLibraryExecution.readyAssetStates.contains(media.attribute("state") ?? "") else { throw blocked("Promotion media is not processed.") }
                let key = group + "/" + kind.rawValue
                libraryGroups[key, default: []].append(.init(storage: .libraryAsset, value: assetID))
                libraryKinds[key] = kind
            }
            for key in libraryGroups.keys {
                guard let contents = libraryGroups[key], let kind = libraryKinds[key] else { throw blocked("Missing media group.") }
                let group = String(key.dropLast(kind.rawValue.count + 1))
                let effect = PPOPromotionMediaEffect(locale: locale, displayGroup: "library-" + group, kind: kind, baseline: [], replacement: contents)
                guard result.updateValue(effect, forKey: effect.key) == nil else { throw blocked("Duplicate promotion media group.") }
            }
            for previews in [false, true] {
                let sets = try await complete { cursor in try await client.promotionLegacySets(localizationID: localization.id, treatment: treatment, previews: previews, cursor: cursor) }
                for set in sets {
                    let parentRelation = treatment ? "appStoreVersionExperimentTreatmentLocalization" : "appStoreVersionLocalization"
                    guard set.type == (previews ? "appPreviewSets" : "appScreenshotSets"), set.relationshipID(parentRelation) == localization.id,
                          let group = set.attribute(previews ? "previewType" : "screenshotDisplayType") else { throw blocked("Legacy set ownership or display group is unproven.") }
                    let rows = try await complete { cursor in try await client.promotionLegacyMedia(setID: set.id, previews: previews, cursor: cursor) }
                    let ids = try await client.promotionLegacyOrder(setID: set.id, previews: previews)
                    guard Set(ids) == Set(rows.map(\.id)), ids.count == rows.count else { throw blocked("Legacy media order is incomplete.") }
                    let byID = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
                    let contents = try ids.map { id -> PPOPromotionMediaIdentity in
                        guard let row = byID[id], row.type == (previews ? "appPreviews" : "appScreenshots"),
                              row.relationshipID(previews ? "appPreviewSet" : "appScreenshotSet") == set.id,
                              let checksum = row.attribute("sourceFileChecksum"),
                              case .object(let delivery)? = row.attributes?[previews ? "videoDeliveryState" : "assetDeliveryState"],
                              delivery["state"] == "COMPLETE" else { throw blocked("Legacy promotion media processing or checksum is unproven.") }
                        return .init(storage: .legacyChecksum, value: checksum.lowercased(), previewFrameTimeCode: previews ? row.attribute("previewFrameTimeCode") : nil)
                    }
                    if contents.isEmpty { continue }
                    let effect = PPOPromotionMediaEffect(locale: locale, displayGroup: "legacy-" + group,
                                                        kind: previews ? .preview : .screenshot, baseline: [], replacement: contents)
                    guard result.updateValue(effect, forKey: effect.key) == nil else { throw blocked("Duplicate legacy display group.") }
                }
            }
        }
        return result
    }

    private func complete(_ fetch: (String?) async throws -> (items: [ASCAssetLibraryResource], pagination: ASCPagination)) async throws -> [ASCAssetLibraryResource] {
        var cursor: String?, cursors = Set<String>(), ids = Set<String>(), values: [ASCAssetLibraryResource] = []
        repeat {
            let page = try await fetch(cursor)
            for row in page.items {
                guard PhasedReleasePolicyContext.validResourceID(row.id), ids.insert(row.id).inserted else { throw blocked("A promotion collection has duplicate or invalid IDs.") }
                values.append(row)
            }
            guard values.count <= 1000 else { throw blocked("Promotion proof exceeds its 1,000-resource collection budget.") }
            guard page.pagination.hasMore else { return values }
            guard let next = page.pagination.nextCursor, cursors.insert(next).inserted else { throw blocked("Promotion pagination is incomplete or looping.") }
            cursor = next
        } while true
    }

    private func versionState(_ version: ASCAssetLibraryResource) throws -> String {
        func normalize(_ value: String?) -> String? { value == "READY_FOR_SALE" ? "READY_FOR_DISTRIBUTION" : value }
        let current = normalize(version.attribute("appVersionState")), legacy = normalize(version.attribute("appStoreState"))
        guard current == nil || legacy == nil || current == legacy, let state = current ?? legacy else { throw blocked("Version state is missing or contradictory.") }
        return state
    }
    private func blocked(_ message: String) -> OpsError { .init(code: .interactionRequired, message: message, details: ["remoteWrites": false]) }
}
