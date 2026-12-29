import Foundation

package typealias AdsFields = [String: JSONValue]

extension JSONValue {
    package var adsObject: AdsFields? { if case .object(let v) = self { v } else { nil } }
    package var adsArray: [JSONValue]? { if case .array(let v) = self { v } else { nil } }
    package var adsString: String? { if case .string(let v) = self { v } else { nil } }
    package var adsInt: Int? { if case .int(let v) = self { v } else { nil } }
    package subscript(ads key: String) -> JSONValue { adsObject?[key] ?? .null }
}

package struct AdsScope: Codable, Equatable, Sendable {
    package let account: Int
    package let market: StoreMarket
    package init(account: Int, market: StoreMarket) throws {
        guard account > 0 else { throw OpsError(code: .usageError, message: "Choose a positive ad account ID.") }
        self.account = account
        self.market = market
    }
}

package enum AdsResource: String, Codable, Sendable {
    case campaigns, adgroups, keywords, creatives, ads
}

package struct AdsPage: Codable, Equatable, Sendable {
    package let page: CPPPage
    package let identity: APICredentialIdentity
    package init(page: CPPPage, identity: APICredentialIdentity) {
        self.page = page
        self.identity = identity
    }
}

package struct AdsChange: Codable, Equatable, Sendable {
    package enum Action: String, Codable, Sendable, CaseIterable {
        case campaign = "create-campaign", group = "create-group", keyword = "create-keyword"
        case creative = "create-creative", ad = "create-ad"
        case budget, groupBid = "group-bid", keywordBid = "keyword-bid", pause, enable
    }
    package let scope: AdsScope
    package let action: Action
    package let currency: String
    package let campaign, group, keyword, creative, ad: Int?
    package let customPage: AdsPage?
    package let name, text, match, amount, start, end: String?

    package init(scope: AdsScope, action: Action, currency: String, campaign: Int?, group: Int?, keyword: Int?,
                 creative: Int?, ad: Int?, name: String?, text: String?, match: String?, amount: String?,
                 start: String?, end: String?, customPage: AdsPage? = nil) throws {
        self.customPage = customPage
        self.scope = scope
        self.action = action
        self.currency = currency
        self.campaign = campaign
        self.group = group
        self.keyword = keyword
        self.creative = creative
        self.ad = ad
        self.name = name
        self.text = text
        self.match = match
        self.amount = amount
        self.start = start
        self.end = end
        try validate()
    }

    package var resource: AdsResource {
        switch action {
        case .campaign, .budget: .campaigns
        case .group, .groupBid: .adgroups
        case .keyword, .keywordBid: .keywords
        case .creative: .creatives
        case .ad: .ads
        case .pause, .enable: ad != nil ? .ads : keyword != nil ? .keywords : group != nil ? .adgroups : .campaigns
        }
    }

    package var targetID: Int? {
        switch action {
        case .campaign, .group, .keyword, .creative, .ad: nil
        case .budget, .groupBid, .keywordBid, .pause, .enable: ad ?? keyword ?? group ?? campaign
        }
    }

    package static func instant(_ string: String) -> Date? {
        guard string.wholeMatch(of: /[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}\.[0-9]{3}/) != nil else { return nil }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(secondsFromGMT: 0)
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSS"
        guard let date = f.date(from: string), f.string(from: date) == string else { return nil }
        return date
    }

    package static func decimal(_ raw: String?) -> Decimal? {
        guard let raw, raw.wholeMatch(of: /(?:0|[1-9][0-9]{0,15})(?:\.[0-9]{1,12})?/) != nil else { return nil }
        return Decimal(string: raw, locale: Locale(identifier: "en_US_POSIX"))
    }

    package func validate() throws {
        let invalid = OpsError(code: .usageError, message: "Supply only the exact parents and fields for this ads action. Check guide --topic ads.")
        guard scope.account > 0, StoreMarket.validID(scope.market.appID),
              scope.market.country.wholeMatch(of: /[A-Z]{2}/) != nil,
              currency.wholeMatch(of: /[A-Z]{3}/) != nil,
              [campaign, group, keyword, creative, ad].compactMap({ $0 }).allSatisfy({ $0 > 0 }),
              (campaign != nil) == ![.campaign, .creative].contains(action),
              (creative != nil) == (action == .ad),
              (name != nil) == [.campaign, .group, .creative, .ad].contains(action),
              (text != nil) == (action == .keyword), (match != nil) == (action == .keyword),
              (start != nil) == [.campaign, .group].contains(action), (end != nil) == (start != nil),
              (amount != nil) == [.campaign, .group, .keyword, .budget, .groupBid, .keywordBid].contains(action)
        else { throw invalid }
        if let customPage {
            guard [.creative, .ad, .enable, .budget, .groupBid, .keywordBid].contains(action),
                  customPage.page.visible else { throw invalid }
            _ = try customPage.identity.validated()
            _ = try customPage.page.publicID(app: scope.market.appID)
        }
        if action == .pause || action == .enable {
            guard ad == nil || keyword == nil, (ad == nil && keyword == nil) || group != nil else { throw invalid }
        } else {
            guard (group != nil) == [.keyword, .ad, .groupBid, .keywordBid].contains(action),
                  (keyword != nil) == (action == .keywordBid), ad == nil else { throw invalid }
        }
        if let label = name ?? text {
            guard !label.isEmpty, label.count <= (name == nil ? 100 : 200),
                  label == label.trimmingCharacters(in: .whitespacesAndNewlines),
                  label.rangeOfCharacter(from: .controlCharacters) == nil else { throw invalid }
        }
        if let match, !["EXACT", "BROAD"].contains(match) { throw invalid }
        if let amount {
            guard let value = Self.decimal(amount), value > 0,
                  amount.wholeMatch(of: /(?:0|[1-9][0-9]{0,8})(?:\.[0-9]{1,2})?/) != nil else {
                throw OpsError(code: .usageError, message: "Use a positive amount with up to nine integer and two fractional digits, without rounding or leading zeros.")
            }
        }
        if let start, let end {
            guard let a = Self.instant(start), let b = Self.instant(end), a < b else {
                throw OpsError(code: .usageError, message: "Choose ordered UTC times in yyyy-MM-ddTHH:mm:ss.SSS format.")
            }
        }
    }

    package func payload() throws -> AdsFields {
        try validate()
        let money: JSONValue = ["amount": .string(amount ?? ""), "currency": .string(currency)]
        let bid: JSONValue = ["bidStrategyType": "MANUAL_CPT", "bidStrategyGoal": "TAP", "bid": money]
        switch action {
        case .campaign:
            return ["adAccountId": .int(scope.account), "name": .string(name!), "status": "PAUSED",
                    "startTime": .string(start!), "endTime": .string(end!), "billingEvent": "TAPS",
                    "promotedObjectType": "APPSTORE_APP", "promotedObjectId": .string(scope.market.appID),
                    "dailyBudget": ["value": money],
                    "bidStrategy": ["bidStrategyType": "MANUAL_CPT", "bidStrategyGoal": "TAP"],
                    "targeting": ["supplySource": ["include": ["APPSTORE"]],
                                  "supplyPlacement": ["include": ["APPSTORE_SEARCH_RESULTS"]],
                                  "countryOrRegion": ["include": [.string(scope.market.country)]]]]
        case .group:
            return ["campaignId": .int(campaign!), "name": .string(name!), "pricingModel": "CPT",
                    "automatedKeywordsOptIn": false, "status": "PAUSED", "bidStrategy": bid,
                    "startTime": .string(start!), "endTime": .string(end!)]
        case .keyword:
            return ["adGroupId": .int(group!), "text": .string(text!), "matchType": .string(match!),
                    "status": "PAUSED", "bid": money]
        case .creative:
            if let customPage {
                let id = try customPage.page.publicID(app: scope.market.appID)
                return ["name": .string(name!), "creativeType": "CUSTOM_PRODUCT_PAGE", "creativeSpec": .object([:]),
                        "destination": ["destinationType": "APP_STORE_PRODUCT_PAGE",
                                        "parameters": ["adamId": .string(scope.market.appID), "productPageId": .string(id)]]]
            }
            return ["name": .string(name!), "creativeType": "DEFAULT_PRODUCT_PAGE", "creativeSpec": .object([:]),
                    "destination": ["destinationType": "APP_STORE_PRODUCT_PAGE", "parameters": ["adamId": .string(scope.market.appID)]]]
        case .ad:
            return ["name": .string(name!), "adGroupId": .int(group!), "creativeId": .int(creative!), "status": "PAUSED"]
        case .budget: return ["dailyBudget": ["value": money]]
        case .groupBid: return ["bidStrategy": bid]
        case .keywordBid: return ["bid": money]
        case .pause: return ["status": "PAUSED"]
        case .enable: return ["status": "ENABLED"]
        }
    }
}

package struct AdsPlan: Codable, Equatable, BetaJournalPlan {
    package static let journalSchemaVersion = "pellar/ads-journal/1.0.0"
    package static let journalSubject = "Apple Ads"
    package var journalEffectID: String { draft.change.action.rawValue }
    package var journalResourceID: String? { draft.change.targetID.map(String.init) }
    package var journalAppID: String { draft.change.scope.market.appID }
    package var desired: AdsFields { draft.request }

    package struct Draft: Codable, Equatable, Sendable {
        package let schemaVersion: String
        package let createdAt, identitySHA256: String
        package let change: AdsChange
        package let context, before, request: AdsFields
        package let authority: String
    }
    package let draft: Draft
    package let planHash: String

    package static func seal(change: AdsChange, context: AdsFields, before: AdsFields, identity: String, at: Date) throws -> Self {
        let draft = Draft(schemaVersion: change.customPage == nil ? "pellar/ads-plan/1.0.0" : "pellar/ads-plan/1.1.0", createdAt: ISO8601DateFormatter().string(from: at),
                          identitySHA256: identity, change: change, context: context, before: before,
                          request: try change.payload(), authority: try authority(change, before))
        let plan = try Self(draft: draft, planHash: CanonicalJSON.sha256(of: draft))
        try plan.validate()
        return plan
    }

    private static func authority(_ change: AdsChange, _ before: AdsFields) throws -> String {
        switch change.action {
        case .enable: return "enable_delivery"
        case .pause: return "pause_delivery"
        case .budget, .groupBid, .keywordBid:
            let row = JSONValue.object(before)
            let old: JSONValue
            switch change.action {
            case .budget: old = row[ads: "dailyBudget"][ads: "value"]
            case .groupBid: old = row[ads: "bidStrategy"][ads: "bid"]
            default: old = row[ads: "bid"]
            }
            guard let amount = AdsChange.decimal(change.amount) else { throw invalid }
            if old == .null, change.action == .keywordBid { return "increase_spend" }
            guard let original = AdsChange.decimal(old[ads: "amount"].adsString), original > 0,
                  old[ads: "currency"] == .string(change.currency), original != amount else {
                throw OpsError(code: .remoteStateError, message: "Missing, unchanged or mismatched baseline money.")
            }
            return amount > original ? "increase_spend" : "decrease_spend"
        default: return "create_inactive"
        }
    }

    private static var invalid: OpsError { .init(code: .integrityError, message: "Invalid Apple Ads plan, scope or hash.") }

    package func validate() throws {
        let c = draft.change
        guard draft.schemaVersion == (c.customPage == nil ? "pellar/ads-plan/1.0.0" : "pellar/ads-plan/1.1.0"), AssetLibraryPlan.validSHA(draft.identitySHA256),
              GrantWindow.timestamp(draft.createdAt) != nil,
              draft.request == (try c.payload()), draft.authority == (try Self.authority(c, draft.before)),
              c.targetID == nil ? draft.before.isEmpty : draft.before["id"] == c.targetID.map(JSONValue.int),
              planHash == (try CanonicalJSON.sha256(of: draft)) else { throw Self.invalid }
        let data = try CanonicalJSON.data(for: self)
        guard data.count <= 4 * 1024 * 1024 else { throw Self.invalid }
        try SecretScanner.rejectSecrets(in: data)
    }

    package static func read<T: Codable>(_ type: T.Type, path: String) throws -> T {
        let isPlan = type == AdsPlan.self
        let subject = isPlan ? "Apple Ads plan" : "Apple Ads authorization"
        let data: Data
        do {
            guard let bytes = try SecureLocalFile.readBoundedRegularFileIfPresent(
                at: path, maximumBytes: isPlan ? 4 * 1024 * 1024 : 16384,
                requiresPrivateOwnership: true, subject: subject
            ) else {
                throw SecureLocalFile.Error("\(subject) does not exist")
            }
            data = bytes
        } catch let error as SecureLocalFile.Error {
            let location = SecretScanner.containsSecretValue(path) ? "[redacted]" : path.debugDescription
            let hint = isPlan
                ? "Check --plan and locate the original plan and its .jsonl journal. Use ads plan only for a new proposal."
                : "Check --authorization and use the private grant for this plan and run."
            throw OpsError(code: .configurationError, message: "\(error.message). File \(location). \(hint)")
        }
        do {
            try SecretScanner.rejectSecrets(in: data)
            let value = try JSONDecoder().decode(type, from: data)
            guard try CanonicalJSON.value(from: data) == CanonicalJSON.value(from: CanonicalJSON.data(for: value)) else { throw invalid }
            if let plan = value as? AdsPlan { try plan.validate() }
            return value
        } catch {
            throw OpsError(code: .configurationError, message: isPlan
                ? "Invalid Apple Ads plan contents. Check the private plan's schema, fields and hash."
                : "Invalid Apple Ads authorization contents. Check the private grant's schema and fields.")
        }
    }
}

package typealias AdsJournalStore = BetaJournalStore<AdsPlan>

package struct AdsGrant: Codable, Sendable {
    package static let schema = "pellar/ads-grant/1.0.0"
    package static let duration = 900
    package let schemaVersion, planHash, runID, authorizationID, authority, confirmationText, authorizedAt, expiresAt: String

    package func authorize(_ plan: AdsPlan, journal: BetaJournal, at: Date) throws {
        try plan.validate()
        try SecretScanner.rejectSecrets(in: CanonicalJSON.data(for: self))
        guard schemaVersion == Self.schema, planHash == plan.planHash, journal.runID == runID,
              journal.events.first?.planHash == planHash, journal.status != "complete", journal.status != "cancelled",
              UUID(uuidString: authorizationID) != nil, authority == plan.draft.authority,
              !confirmationText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let window = GrantWindow(authorizedAt: authorizedAt, expiresAt: expiresAt),
              let issued = GrantWindow.timestamp(journal.events[0].occurredAt), window.authorizedAt >= issued,
              window.permits(at: at, maximumDuration: TimeInterval(Self.duration)),
              !journal.events.contains(where: { $0.kind == .abortedNoWrite && $0.evidence["authorization_id"] == .string(authorizationID) }),
              try journal.intent == nil || journal.intent?.evidence["authorization_sha256"] == .string(try CanonicalJSON.sha256(of: self))
        else { throw OpsError(code: .authorizationError, message: "Record fresh direct consent for this plan, run and authority within 15 minutes. Never reuse a grant.") }
    }
}
