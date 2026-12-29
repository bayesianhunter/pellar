import Foundation

/// Only the approved version is eligible for distribution. ASC resource IDs
/// and the public ppid have separate roles and need not have the same shape.
public struct CPPPage: Codable, Equatable, Sendable {
    public let id, name, version, localization, locale: String
    public package(set) var url: String?
    public let promotionalText: String?
    public var visible: Bool

    package init(id: String, name: String, url: String?, version: String, localization: String,
                 locale: String, promotionalText: String?, visible: Bool) {
        self.id = id
        self.name = name
        self.url = url
        self.version = version
        self.localization = localization
        self.locale = locale
        self.promotionalText = promotionalText
        self.visible = visible
    }

    package func publicID(app: String) throws -> String { try Self.publicID(url, app: app) }

    package static func publicID(_ url: String?, app: String) throws -> String {
        guard let url, let link = URLComponents(string: url), link.scheme == "https", link.host == "apps.apple.com",
              link.user == nil, link.password == nil, link.port == nil,
              link.path.split(separator: "/").last == "id\(app)",
              let ids = link.queryItems?.filter({ $0.name == "ppid" }), ids.count == 1,
              let raw = ids.first?.value, let id = UUID(uuidString: raw) else {
            throw OpsError(code: .remoteStateError, message: "Cannot verify the selected app and a unique ppid in Apple's page URL.")
        }
        return id.uuidString.lowercased()
    }
}

public struct CPPDistribution: Codable, Equatable, Sendable {
    public struct PublishedLocale: Codable, Equatable, Sendable {
        public let localization: String
        public let promotionalText: String?
        public let keywords: [String]

        package init(localization: String, promotionalText: String?, keywords: [String]) {
            self.localization = localization
            self.promotionalText = promotionalText
            self.keywords = keywords
        }
    }

    public let identity: APICredentialIdentity
    public var page: CPPPage
    public let sourceVersion, sourceLocalization: String?
    public let sourceCandidates: [String]?
    public let approved: [String]
    public var current: [String]
    public let otherPages: [String: [String]]
    /// The copy and keyword links of every approved locale, read before showing the page.
    /// Promotional text can change without a new version, so IDs alone do not seal the copy.
    /// Apple does not document whether hiding a page retains or clears them.
    public let publication: [String: PublishedLocale]?

    package init(identity: APICredentialIdentity, page: CPPPage, sourceVersion: String? = nil,
                 sourceLocalization: String? = nil, approved: [String] = [], current: [String] = [],
                 otherPages: [String: [String]] = [:], publication: [String: PublishedLocale]? = nil, sourceCandidates: [String]? = nil) {
        self.sourceCandidates = sourceCandidates
        self.identity = identity
        self.page = page
        self.sourceVersion = sourceVersion
        self.sourceLocalization = sourceLocalization
        self.approved = approved
        self.current = current
        self.otherPages = otherPages
        self.publication = publication
    }

    /// Exact bytes. String equality would accept another Unicode spelling of an ID, which is a different resource.
    public static func == (a: Self, b: Self) -> Bool {
        guard let a = try? CanonicalJSON.data(for: a), let b = try? CanonicalJSON.data(for: b) else { return false }
        return a == b
    }

    package func conflicts(for result: [String]) -> [String] {
        result.isEmpty ? [] : otherPages.filter { $0.value == result }.keys.sorted()
    }
}

extension [String] {
    /// String equality also accepts other Unicode spellings of the same text. An opaque ID is its exact bytes.
    package func containsExactly(_ id: String) -> Bool { contains { $0.utf8.elementsEqual(id.utf8) } }
}

public struct CPPChange: Codable, Equatable, Sendable {
    public let before: CPPDistribution
    public let keywords: [String]
    public let visible: Bool?

    package init(before: CPPDistribution, keywords: [String], visible: Bool?) {
        self.before = before
        self.keywords = keywords.sorted()
        self.visible = visible
    }

    public var target: String { visible == nil ? before.page.localization : before.page.id }

    public func result(_ action: ProductPageAction) throws -> CPPDistribution {
        _ = try before.identity.validated()
        let invalid = OpsError(code: .configurationError, message: "Choose an exact, nonredundant visibility change or a distinct set of approved additions or existing removals.")
        let p = before.page
        guard [p.id, p.version, p.localization, p.locale].allSatisfy(AssetLibraryPlan.validID) else { throw invalid }
        var next = before
        if action == .pageVisibility {
            guard let visible, visible != p.visible, keywords.isEmpty, before.sourceVersion == nil, before.sourceCandidates == nil,
                  before.sourceLocalization == nil, before.approved.isEmpty, before.current.isEmpty,
                  before.otherPages.isEmpty else { throw invalid }
            if let locales = before.publication {
                guard visible, locales[p.locale]?.localization == p.localization,
                      Set(locales.values.map(\.localization)).count == locales.count,
                      locales.allSatisfy({ locale, value in
                          AssetLibraryPlan.validID(locale) && AssetLibraryPlan.validID(value.localization)
                              && value.keywords == Set(value.keywords).sorted()
                      }) else { throw invalid }
            }
            next.page.visible = visible
            return next
        }
        // IDs are opaque bytes. String equality also accepts other Unicode spellings of the same text.
        let offered = action == .addPageKeywords ? before.approved : before.current
        guard keywords.allSatisfy(offered.containsExactly) else { throw invalid }
        let old = Set(before.current), delta = Set(keywords)
        guard visible == nil, before.publication == nil, !delta.isEmpty, delta.count == keywords.count,
              keywords.allSatisfy({ !$0.isEmpty && !$0.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) }),
              before.sourceLocalization != nil, before.sourceVersion != nil else { throw invalid }
        if let candidates = before.sourceCandidates {
            guard candidates.count > 1, candidates == Set(candidates).sorted(),
                  let selected = before.sourceVersion, candidates.contains(selected) else { throw invalid }
        }
        switch action {
        case .addPageKeywords:
            guard delta.isDisjoint(with: old), delta.isSubset(of: before.approved) else { throw invalid }
            next.current = old.union(delta).sorted()
        case .removePageKeywords:
            guard delta.isSubset(of: old) else { throw invalid }
            next.current = old.subtracting(delta).sorted()
        default: throw invalid
        }
        let conflicts = before.conflicts(for: next.current)
        guard conflicts.isEmpty else {
            throw OpsError(code: .remoteStateError, message: "Another approved page uses this keyword combination.",
                           details: ["pages": .array(conflicts.map(JSONValue.string))])
        }
        return next
    }

    /// The sealed result, or the same page without its URL when ASC stops returning one for a hidden page.
    /// Any other difference is a different page.
    package func observed(_ action: ProductPageAction, as fresh: CPPDistribution) throws -> CPPDistribution? {
        var expected = try result(action)
        if visible == false, fresh.page.url == nil { expected.page.url = nil }
        return fresh == expected ? expected : nil
    }

    /// Every distribution record that can complete this change.
    package func completions(_ action: ProductPageAction) throws -> [JSONValue] {
        var after = try result(action)
        var records = [try evidence(of: after)]
        if visible == false, after.page.url != nil {
            after.page.url = nil
            records.append(try evidence(of: after))
        }
        return records
    }

    public func evidence(_ action: ProductPageAction) throws -> JSONValue {
        try evidence(of: result(action))
    }

    package func evidence(of after: CPPDistribution) throws -> JSONValue {
        var fields: [String: JSONValue] = ["page": .string(after.page.id), "version": .string(after.page.version),
                "locale": .string(after.page.locale), "localization": .string(after.page.localization),
                "visible": .bool(after.page.visible), "url": after.page.url.map(JSONValue.string) ?? .null,
                "keywords": visible == nil ? .array(after.current.map(JSONValue.string)) : .null,
                "signer": before.identity.json, "searchExposureVerified": false]
        if let locales = after.publication {
            fields["publication"] = try CanonicalJSON.value(from: CanonicalJSON.data(for: locales))
        }
        return .object(fields)
    }
}

/// Whether a search term can be linked to a page in one locale. Apple offers
/// page keywords only from entries of the latest approved version's keyword
/// field. `appKeywords` carry no text, so a term maps to a returned ID only
/// when that ID equals the term exactly. The tool never composes copy.
public struct CPPKeywordEligibility: Encodable, Equatable, Sendable {
    public enum Status: String, Encodable, Sendable {
        /// A returned approved ID equals the term. Check peer pages with --page before adding.
        case bindable
        /// An exact entry of the source field, but no returned ID equals it.
        case notOffered = "not_offered"
        /// An exact entry of a distributable version created after the selected source.
        case newerSource = "newer_source"
        /// An exact entry of a distributable version whose order against the source is unknown.
        case unorderedSource = "unordered_source"
        /// An exact entry of a version that is not yet distributable.
        case pendingVersion = "pending_version"
        /// No exact entry in the source or any pending version.
        case absent
    }

    public struct Version: Encodable, Equatable, Sendable {
        public let id: String
        public let versionString: String?
        public let state: String
        /// The locale's keyword field, nil when the version has no such localization.
        public let keywords: String?

        package init(id: String, versionString: String?, state: String, keywords: String?) {
            self.id = id
            self.versionString = versionString
            self.state = state
            self.keywords = keywords
        }

        private enum CodingKeys: String, CodingKey { case id, versionString, state, keywords }

        public func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(id, forKey: .id)
            try c.encode(versionString, forKey: .versionString)
            try c.encode(state, forKey: .state)
            try c.encode(keywords, forKey: .keywords)
        }
    }

    private enum CodingKeys: String, CodingKey {
        case term, status, keywordID, inSourceKeywordField, newerSources, unorderedSources, pendingVersions, otherSpellings, next
    }

    /// Writes keywordID as null rather than omitting it.
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(term, forKey: .term)
        try c.encode(status, forKey: .status)
        try c.encode(keywordID, forKey: .keywordID)
        try c.encode(inSourceKeywordField, forKey: .inSourceKeywordField)
        try c.encode(newerSources, forKey: .newerSources)
        try c.encode(unorderedSources, forKey: .unorderedSources)
        try c.encode(pendingVersions, forKey: .pendingVersions)
        try c.encode(otherSpellings, forKey: .otherSpellings)
        try c.encode(next, forKey: .next)
    }

    public let term: String
    public let status: Status
    public let keywordID: String?
    public let inSourceKeywordField: Bool
    /// Newer distributable versions whose field contains the exact entry.
    public let newerSources: [String]
    /// Distributable versions whose field contains the exact entry, when a creation date is missing.
    public let unorderedSources: [String]
    /// Pending versions whose field contains the exact entry.
    public let pendingVersions: [String]
    /// Field entries that equal the term only after case and width folding.
    public let otherSpellings: [String]
    public let next: String

    package static func validTerm(_ term: String) -> Bool {
        !term.isEmpty && term.count <= 100 && term == term.trimmingCharacters(in: .whitespacesAndNewlines)
            && !term.contains(",") && !term.contains("，")
            && !term.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }

    package static func classify(terms: [String], locale: String, approved: [String], sourceVersion: String,
                                 sourceField: String?, newer: [Version] = [], unordered: [Version] = [],
                                 pending: [Version]) throws -> [Self] {
        guard !terms.isEmpty, terms.count <= 50, Set(terms).count == terms.count, terms.allSatisfy(validTerm) else {
            throw OpsError(code: .usageError, message: "Repeat --term with up to 50 distinct keyword entries, each without commas or surrounding spaces.")
        }
        let source = StoreKeywordCoverage.entries(sourceField)
        return terms.map { term in
            let folded = StoreKeywordCoverage.fold(term)
            let fields = [sourceField] + (newer + unordered + pending).map(\.keywords)
            let spellings = Set(fields.flatMap { StoreKeywordCoverage.entries($0) }.filter {
                $0 != term && StoreKeywordCoverage.fold($0) == folded
            }).sorted()
            let inSource = source.contains(term)
            func holding(_ versions: [Version]) -> [String] {
                versions.filter { StoreKeywordCoverage.entries($0.keywords).contains(term) }.map(\.id).sorted()
            }
            let later = holding(newer), undated = holding(unordered), waiting = holding(pending)
            // Report the ID exactly as ASC returned it, even when the typed term is only canonically equal.
            let id = approved.first { $0 == term }
            let status: Status, next: String
            if let id {
                status = .bindable
                next = "Inspect --page PAGE --source-version-id \(sourceVersion) for peer conflicts, then plan --action add --keyword \(id)."
            } else if inSource {
                status = .notOffered
                next = "ASC returned no approved ID equal to this entry. IDs are opaque: inspect keywordSource.approved and never derive an ID from text."
            } else if !later.isEmpty {
                status = .newerSource
                next = "\(later.joined(separator: ", ")) is distributable and newer than the selected source. Confirm the latest approved release and rerun with its --source-version-id."
            } else if !undated.isEmpty {
                status = .unorderedSource
                next = "\(undated.joined(separator: ", ")) is distributable, but a creation date is missing, so its order against the selected source is unknown. Check the latest approved release in App Store Connect and rerun with its --source-version-id."
            } else if !waiting.isEmpty {
                status = .pendingVersion
                next = "Once \(waiting.joined(separator: ", ")) is approved and distributable, rerun with its --source-version-id."
            } else if !spellings.isEmpty {
                status = .absent
                next = "Check the existing spelling \(spellings.joined(separator: ", ")) with --term before adding another entry to appStore.localizations.\(locale).keywords."
            } else {
                status = .absent
                next = "Add the exact entry to appStore.localizations.\(locale).keywords in a release plan. After approval rerun with the new --source-version-id."
            }
            return Self(term: term, status: status, keywordID: id, inSourceKeywordField: inSource, newerSources: later,
                        unorderedSources: undated, pendingVersions: waiting, otherSpellings: spellings, next: next)
        }
    }
}
