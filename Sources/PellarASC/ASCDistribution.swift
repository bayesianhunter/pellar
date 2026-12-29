import Foundation
import PellarCore

extension ASCClient {
    /// IDs are opaque, including when they happen to look like a phrase.
    private func keywordIDs(_ path: String, query: [String: String] = [:]) async throws -> [String] {
        let error = OpsError(code: .remoteStateError, message: "Incomplete or ambiguous keyword collection.")
        let rows: [ASCAssetLibraryResource] = try await fetchAll(path: path + "/searchKeywords", query: query, incomplete: error)
        guard rows.allSatisfy({ $0.type == "appKeywords" && !$0.id.isEmpty }),
              Set(rows.map(\.id)).count == rows.count else { throw error }
        return rows.map(\.id).sorted()
    }

    private func approvedLocalizations(_ page: String) async throws -> (version: ASCAssetLibraryResource, rows: [ASCAssetLibraryResource])? {
        let invalid = OpsError(code: .remoteStateError, message: "Unverified page version or localization ownership.")
        let versions = try await productReviewCollection(path: "/v1/appCustomProductPages/\(try Self.assetIdentifier(page))/appCustomProductPageVersions",
                                                         include: "appCustomProductPage")
        let live = versions.filter { $0.attribute("state") == "APPROVED" }
        guard live.count <= 1, versions.allSatisfy({ $0.type == "appCustomProductPageVersions"
            && $0.relationshipID("appCustomProductPage") == page && $0.attribute("state") != nil }) else { throw invalid }
        guard let version = live.first else { return nil }
        let rows = try await productReviewCollection(path: "/v1/appCustomProductPageVersions/\(try Self.assetIdentifier(version.id))/appCustomProductPageLocalizations",
                                                     include: "appCustomProductPageVersion")
        guard Set(rows.compactMap { $0.attribute("locale") }).count == rows.count,
              rows.allSatisfy({ $0.type == "appCustomProductPageLocalizations"
                && $0.relationshipID("appCustomProductPageVersion") == version.id }) else { throw invalid }
        return (version, rows)
    }

    package func approvedPage(app: String, page: String, locale: String) async throws -> CPPPage {
        try await approvedDetails(app: app, page: page, locale: locale).page
    }

    /// The approved page with its version's deep link. ASC returns an explicit null when none is
    /// configured, so nil means the field was not returned.
    package func approvedDestination(app: String, page: String, locale: String) async throws -> (page: CPPPage, deepLink: JSONValue?) {
        let details = try await approvedDetails(app: app, page: page, locale: locale)
        return (details.page, details.version.attributes?["deepLink"])
    }

    private func approvedDetails(app: String, page: String, locale: String) async throws
        -> (page: CPPPage, version: ASCAssetLibraryResource, localizations: [ASCAssetLibraryResource]) {
        let row = try await customProductPage(id: page)
        let invalid = OpsError(code: .remoteStateError, message: "Require this app's exact page, visibility and approved localization. Check custom-product-pages show.")
        guard row.id == page, row.type == "appCustomProductPages", row.relationshipID("app") == app,
              case .bool(let visible) = row.attributes?["visible"], let name = row.attribute("name") else { throw invalid }
        guard let (version, rows) = try await approvedLocalizations(page),
              let loc = rows.first(where: { $0.attribute("locale") == locale }) else { throw invalid }
        return (CPPPage(id: page, name: name, url: row.attribute("url"), version: version.id, localization: loc.id, locale: locale,
                        promotionalText: loc.attribute("promotionalText"), visible: visible), version, rows)
    }

    package func pageKeywordIDs(localization: String) async throws -> [String] {
        try await keywordIDs("/v1/appCustomProductPageLocalizations/\(try Self.assetIdentifier(localization))")
    }

    package enum DistributionScope { case keywords, show, hide }

    package func distribution(app: String, page: String, locale: String, identity: APICredentialIdentity,
                              scope: DistributionScope, sourceVersionID: String? = nil) async throws -> CPPDistribution {
        let (target, _, localizations) = try await approvedDetails(app: app, page: page, locale: locale)
        if scope == .hide { return .init(identity: identity, page: target) }
        if scope == .show {
            // Check both the preview and the fresh pre-dispatch read. A bad link must never prevent hiding.
            _ = try target.publicID(app: app)
            var publication: [String: CPPDistribution.PublishedLocale] = [:]
            for row in localizations {
                guard let language = row.attribute("locale"), AssetLibraryPlan.validID(language) else {
                    throw OpsError(code: .remoteStateError, message: "Missing approved locale for publication.")
                }
                publication[language] = try await .init(localization: row.id, promotionalText: row.attribute("promotionalText"),
                                                        keywords: pageKeywordIDs(localization: row.id))
            }
            return .init(identity: identity, page: target, publication: publication)
        }
        let source = try await keywordSource(app: app, locale: locale, sourceVersionID: sourceVersionID)
        let invalid = OpsError(code: .remoteStateError, message: "Require the complete page inventory for this app.")
        let pages = try await productReviewCollection(path: "/v1/apps/\(try Self.assetIdentifier(app))/appCustomProductPages", include: "app")
        guard pages.contains(where: { $0.id == page }), pages.allSatisfy({ $0.type == "appCustomProductPages" && $0.relationshipID("app") == app }) else { throw invalid }
        var peers: [String: [String]] = [:]
        for other in pages where other.id != page {
            if let loc = try await approvedLocalizations(other.id)?.rows.first(where: { $0.attribute("locale") == locale }) {
                guard loc.id != target.localization else { throw invalid }
                peers[other.id] = try await pageKeywordIDs(localization: loc.id)
            }
        }
        let current = try await pageKeywordIDs(localization: target.localization)
        return .init(identity: identity, page: target, sourceVersion: source.versionID, sourceLocalization: source.localizationID,
                     approved: source.approved, current: current, otherPages: peers, sourceCandidates: source.sourceCandidates)
    }

    package struct KeywordSource: Encodable, Sendable {
        let versionID: String
        let versionString: String?
        let localizationID: String
        let sourceCandidates: [String]?
        let approved: [String]
        /// The selected localization's keyword field as ASC returns it.
        let keywordField: String?

        private enum CodingKeys: String, CodingKey { case versionID, versionString, localizationID, sourceCandidates, approved, keywordField }

        /// keywordField is null rather than omitted; the other optionals keep their original shape.
        package func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(versionID, forKey: .versionID)
            try c.encodeIfPresent(versionString, forKey: .versionString)
            try c.encode(localizationID, forKey: .localizationID)
            try c.encodeIfPresent(sourceCandidates, forKey: .sourceCandidates)
            try c.encode(approved, forKey: .approved)
            try c.encode(keywordField, forKey: .keywordField)
        }
    }

    package func keywordSource(app: String, locale: String, sourceVersionID: String?) async throws -> KeywordSource {
        try await keywordContext(app: app, locale: locale, sourceVersionID: sourceVersionID).source
    }

    /// Classifies exact keyword entries against the selected source and every version that may still become distributable.
    package func keywordEligibility(app: String, locale: String, sourceVersionID: String?, terms: [String]) async throws
        -> (source: KeywordSource, terms: [CPPKeywordEligibility], newer: [CPPKeywordEligibility.Version],
            unordered: [CPPKeywordEligibility.Version], pending: [CPPKeywordEligibility.Version]) {
        _ = try CPPKeywordEligibility.classify(terms: terms, locale: locale, approved: [], sourceVersion: "", sourceField: nil, pending: [])
        let (source, versions) = try await keywordContext(app: app, locale: locale, sourceVersionID: sourceVersionID)
        let selected = versions.first { $0.id == source.versionID }.flatMap(Self.created)
        var newer: [CPPKeywordEligibility.Version] = [], unordered = newer, pending = newer
        for version in versions where version.id != source.versionID {
            let state = Self.versionState(version) ?? ""
            let distributable = Self.distributable.contains(state)
            // Without both creation dates the order is unknown. Such a version is checked, but never called newer.
            let isNewer = selected.flatMap { selected in Self.created(version).map { $0 > selected } }
            if distributable { guard isNewer != false else { continue } }
            else { guard !["REPLACED_WITH_NEW_VERSION", "INVALID_BINARY"].contains(state) else { continue } }
            let row = try await versionLocalization(version.id, locale: locale, required: false)
            let item = CPPKeywordEligibility.Version(id: version.id, versionString: version.attribute("versionString"), state: state,
                                                     keywords: row?.attribute("keywords"))
            if !distributable { pending.append(item) } else if isNewer == true { newer.append(item) } else { unordered.append(item) }
        }
        let terms = try CPPKeywordEligibility.classify(terms: terms, locale: locale, approved: source.approved,
            sourceVersion: source.versionID, sourceField: source.keywordField, newer: newer,
            unordered: unordered, pending: pending)
        return (source, terms, newer, unordered, pending)
    }

    /// Nil when ASC returns no date or one that cannot be read. Offsets differ, so the text itself has no order.
    private static func created(_ version: ASCAssetLibraryResource) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return version.attribute("createdDate").flatMap { ISO8601DateFormatter().date(from: $0) ?? fractional.date(from: $0) }
    }

    private static let distributable: Set<String> = ["READY_FOR_DISTRIBUTION", "READY_FOR_SALE"]

    private static func versionState(_ version: ASCAssetLibraryResource) -> String? {
        version.attribute("appVersionState") ?? version.attribute("appStoreState")
    }

    private func versionLocalization(_ version: String, locale: String, required: Bool) async throws -> ASCAssetLibraryResource? {
        let invalid = OpsError(code: .remoteStateError, message: "Require verified iOS versions and a unique matching localization for this app.")
        let rows = try await productReviewCollection(path: "/v1/appStoreVersions/\(try Self.assetIdentifier(version))/appStoreVersionLocalizations",
                                                     include: "appStoreVersion")
        let matches = rows.filter { $0.attribute("locale") == locale }
        guard matches.count <= 1, matches.allSatisfy({ $0.type == "appStoreVersionLocalizations" && $0.relationshipID("appStoreVersion") == version }),
              !required || matches.count == 1 else { throw invalid }
        return matches.first
    }

    private func keywordContext(app: String, locale: String, sourceVersionID: String?) async throws
        -> (source: KeywordSource, versions: [ASCAssetLibraryResource]) {
        let invalid = OpsError(code: .remoteStateError, message: "Require verified iOS versions and a unique matching localization for this app.")
        let versions = try await productReviewAppVersions(appID: app, platform: "IOS")
        guard Set(versions.map(\.id)).count == versions.count, versions.allSatisfy({
            $0.type == "appStoreVersions" && $0.attribute("platform") == "IOS" && $0.relationshipID("app") == app &&
                Self.versionState($0) != nil
        }) else { throw invalid }
        let ready = versions.filter { Self.distributable.contains(Self.versionState($0) ?? "") }
        let selected = ready.filter { sourceVersionID == nil || $0.id == sourceVersionID }
        guard selected.count == 1, let version = selected.first else {
            // Newest first by creation instant, unknown dates last. Apple offers only the latest approved version's keywords.
            let dates = Dictionary(uniqueKeysWithValues: ready.map { ($0.id, Self.created($0) ?? .distantPast) })
            let choices: [JSONValue] = ready.sorted {
                (dates[$0.id]!, $1.id) > (dates[$1.id]!, $0.id)
            }.map {
                ["id": .string($0.id), "versionString": $0.attribute("versionString").map(JSONValue.string) ?? .null,
                 "createdDate": $0.attribute("createdDate").map(JSONValue.string) ?? .null]
            }
            throw OpsError(code: .remoteStateError, message: "Verify a distributable iOS version and select its exact --source-version-id.",
                           details: ["sourceVersions": .array(choices)])
        }
        guard let source = try await versionLocalization(version.id, locale: locale, required: true) else { throw invalid }
        let available = try await keywordIDs("/v1/apps/\(try Self.assetIdentifier(app))", query: ["filter[platform]": "IOS", "filter[locale]": locale])
        // Match exact bytes. A Set of strings would also match, and could return, another Unicode spelling.
        let approved = try await keywordIDs("/v1/appStoreVersionLocalizations/\(try Self.assetIdentifier(source.id))")
            .filter(available.containsExactly)
        return (.init(versionID: version.id, versionString: version.attribute("versionString"), localizationID: source.id,
                      sourceCandidates: ready.count > 1 ? ready.map(\.id).sorted() : nil,
                      approved: approved, keywordField: source.attribute("keywords")), versions)
    }

    private func distributionRequest(_ change: CPPChange, action: ProductPageAction) throws -> ASCRequest {
        _ = try change.result(action)
        let id = try Self.assetIdentifier(change.target)
        if let visible = change.visible {
            return try .init(method: "PATCH", path: "/v1/appCustomProductPages/\(id)",
                             body: Self.jsonBody(["data": ["type": "appCustomProductPages", "id": id, "attributes": ["visible": visible]]]))
        }
        return try .init(method: action == .addPageKeywords ? "POST" : "DELETE",
                         path: "/v1/appCustomProductPageLocalizations/\(id)/relationships/searchKeywords",
                         body: Self.jsonBody(["data": change.keywords.map { ["type": "appKeywords", "id": $0] }]))
    }

    /// Checks the exact write against the transport's signer routes. Nothing is sent.
    package func validateDistribution(_ change: CPPChange, action: ProductPageAction) throws {
        try transport.validate(distributionRequest(change, action: action))
    }

    package func changeDistribution(_ change: CPPChange, action: ProductPageAction) async throws {
        let request = try distributionRequest(change, action: action)
        guard change.visible != nil else {
            _ = try await sendExpectingSuccess(request)
            return
        }
        let row: ASCAssetLibraryResource = try await sendAndDecodeSingle(request)
        guard row.type == "appCustomProductPages", row.id == change.target else {
            throw OpsError(code: .remoteStateError, message: "Unexpected visibility response.")
        }
    }
}
