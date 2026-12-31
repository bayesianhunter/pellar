import PellarASC
import PellarCore
import Foundation
import CryptoKit

/// A server-selected start date is evidence only for the offer in this run's original 201.
public struct DefaultTrialReceipt: Sendable {
    package static let unverifiable = "The original private 201 does not verify the exact trial terms and Apple-selected date. Reconcile the offer manually. Do not resend."
    package let planHash: String
    let id: String
    let startDate: JSONValue

    package static func required(for input: APIOperationInput) -> Bool {
        guard input.operationID == "subscriptionIntroductoryOffers_createInstance",
              let fields = input.body?["data"]?["attributes"] else { return false }
        return fields["offerMode"] == "FREE_TRIAL" && (fields["startDate"] ?? .null) == .null
    }

    package init?(plan: APIMutationPlan, journal: APIMutationJournal, bytes: Data) {
        let input = plan.draft.input
        guard Self.required(for: input),
              let request = input.body?["data"], case .object(let fields)? = request["attributes"],
              let receipt = journal.httpSuccess, receipt.planHash == plan.planHash,
              receipt.evidence["http_status"] == 201, receipt.evidence["response_bytes"] == .int(bytes.count),
              receipt.evidence["response_sha256"] == .string(SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()),
              let doc = try? CanonicalJSON.value(from: bytes), doc["errors"] == nil,
              let row = doc["data"], let id = row.resourceID(ofType: "subscriptionIntroductoryOffers"),
              APIMutationJournal.validCreatedID(id), case .object(let actual)? = row["attributes"],
              case .string(let day)? = actual["startDate"],
              fields.allSatisfy({ $0.key == "startDate" || actual[$0.key] == $0.value }) else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd"
        guard let date = formatter.date(from: day), formatter.string(from: date) == day else { return nil }
        for key in ["subscription", "territory"] {
            if let link = row["relationships"]?[key]?["data"], link != request["relationships"]?[key]?["data"] { return nil }
        }
        if let point = row["relationships"]?["subscriptionPricePoint"]?["data"], point != .null,
           point != request["relationships"]?["subscriptionPricePoint"]?["data"] { return nil }
        self.planHash = plan.planHash
        self.id = id
        self.startDate = .string(day)
    }
}

struct SubscriptionTermsObservation {
    private enum Terms: String, CaseIterable {
        case price = "subscriptionPrices"
        case offer = "subscriptionIntroductoryOffers"
        case promotion = "subscriptionPromotionalOffers"

        var relationship: String {
            switch self {
            case .price: "prices"
            case .offer: "introductoryOffers"
            case .promotion: "promotionalOffers"
            }
        }
    }

    private struct Group {
        let kind: Terms
        let inline: [JSONValue]
        // A standalone create is additive. An explicit PATCH list must match in full, including [].
        let retained: Set<String>?
    }

    private let subscriptionID: String
    private let groups: [Group]
    private let tiers: [String: JSONValue]
    private let metadata: [String: JSONValue]
    private let retentionMessage: String?
    private let retentionOffers: Set<String>?

    init?(input: APIOperationInput) {
        guard let operation = ProductConfiguration(input: input), let body = input.body, let data = body["data"],
              case .array(let included) = body["included"] ?? [] else { return nil }
        var inlineTiers: [String: JSONValue] = [:]
        for tier in included where tier["type"] == "subscriptionPriceTiers" {
            guard let id = tier.resourceID(ofType: "subscriptionPriceTiers"), inlineTiers[id] == nil,
                  case .int(let quantity)? = tier["attributes"]?["minQuantity"], quantity > 0,
                  let point = tier["relationships"]?["subscriptionPricePoint"]?["data"]?.resourceID(ofType: "subscriptionPricePoints"),
                  PhasedReleasePolicyContext.validResourceID(point) else { return nil }
            inlineTiers[id] = tier
        }
        tiers = inlineTiers
        let resources = included.filter { $0["type"] != "subscriptionPriceTiers" }
        switch operation {
        case .subscriptionUpdate:
            guard let id = data.resourceID(ofType: "subscriptions"), input.path["id"] == .string(id),
                  case .object(let fields) = data["attributes"] ?? [:],
                  case .object(let relationships)? = data["relationships"],
                  let terms = Self.inlineTerms(relationships: relationships, terms: resources) else { return nil }
            subscriptionID = id
            groups = terms
            metadata = fields
            if let link = relationships["retentionMessage"] {
                guard let message = link["data"]?.resourceID(ofType: "retentionMessages"),
                      PhasedReleasePolicyContext.validResourceID(message) else { return nil }
                retentionMessage = message
            } else { retentionMessage = nil }
            if let link = relationships["retentionMessageOffers"] {
                guard let offers = link["data"]?.resourceIDs(ofType: "retentionOffers"),
                      offers.allSatisfy(PhasedReleasePolicyContext.validResourceID) else { return nil }
                retentionOffers = offers
            } else { retentionOffers = nil }
        case .subscriptionPrice, .introductoryOffer:
            let kind: Terms = operation == .subscriptionPrice ? .price : .offer
            guard let id = data["relationships"]?["subscription"]?["data"]?.resourceID(ofType: "subscriptions"),
                  resources.isEmpty,
                  data["type"] == .string(kind.rawValue) else { return nil }
            subscriptionID = id
            groups = [Group(kind: kind, inline: [data], retained: nil)]
            metadata = [:]
            retentionMessage = nil
            retentionOffers = nil
        default: return nil
        }
        guard PhasedReleasePolicyContext.validResourceID(subscriptionID) else { return nil }
        var used = Set<String>()
        for group in groups {
            let plan = group.kind == .price ? "planType" : "targetSubscriptionPlanType"
            for term in group.inline {
                // The new price cannot prove which previous price Apple preserved.
                guard case .string(let value)? = term["attributes"]?[plan], !value.isEmpty,
                      (term["attributes"]?["preserveCurrentPrice"] ?? .null) == .null else { return nil }
                if let link = term["relationships"]?["additionalPriceTiers"] {
                    guard group.kind == .price, let ids = link["data"]?.resourceIDs(ofType: "subscriptionPriceTiers"),
                          ids.subtracting(inlineTiers.keys).allSatisfy(PhasedReleasePolicyContext.validResourceID) else { return nil }
                    let linked = ids.intersection(inlineTiers.keys)
                    guard linked.isDisjoint(with: used) else { return nil }
                    used.formUnion(linked)
                }
                if let parent = term["relationships"]?["subscription"],
                   parent["data"]?.resourceID(ofType: "subscriptions") != subscriptionID { return nil }
                if group.kind == .promotion, let prices = term["relationships"]?["prices"] {
                    guard let ids = prices["data"]?.resourceIDs(ofType: "subscriptionPromotionalOfferPrices"),
                          ids.allSatisfy(PhasedReleasePolicyContext.validResourceID) else { return nil }
                }
            }
        }
        guard used.count == inlineTiers.count else { return nil }
    }

    func matches(transport: any ASCTransporting, catalog: OfficialAPICatalog, defaultTrial: DefaultTrialReceipt? = nil) async throws -> Bool {
        let reader = try ProtectedAPIReader(transport: transport, catalog: catalog, requirePageEvidence: true)
        if !metadata.isEmpty {
            let row = try await reader.one("/v1/subscriptions/{id}", id: subscriptionID, type: "subscriptions")
            guard metadata.allSatisfy({ row["attributes"]?[$0.key] == $0.value }) else { return false }
        }
        if let retentionMessage {
            _ = try await reader.one("/v1/subscriptions/{id}/relationships/retentionMessage", id: subscriptionID,
                type: "retentionMessages", expectedID: retentionMessage)
        }
        if let retentionOffers {
            let rows = try await reader.list("/v1/subscriptions/{id}/relationships/retentionMessageOffers",
                id: subscriptionID, type: "retentionOffers")
            guard JSONValue.array(rows.map(JSONValue.object)).resourceIDs(ofType: "retentionOffers") == retentionOffers else { return false }
        }
        for group in groups {
            let kind = group.kind
            let include: JSONValue = kind == .promotion ? ["subscription"] : ["territory", "subscriptionPricePoint"]
            var filters: [String: JSONValue] = ["include": include]
            // Price history grows with every market and change. A standalone price needs only the rows at its price point.
            if kind == .price, group.retained == nil,
               let point = group.inline.first?["relationships"]?["subscriptionPricePoint"]?["data"]?["id"] {
                filters["filter[subscriptionPricePoint]"] = [point]
            }
            let rows = try await reader.list("/v1/subscriptions/{id}/" + kind.relationship,
                id: subscriptionID, type: kind.rawValue, filters: filters)
            guard group.inline.count <= rows.count else { return false }
            var matched = group.retained ?? []
            if let retained = group.retained {
                guard rows.count == retained.count + group.inline.count,
                      let actual = JSONValue.array(rows.map(JSONValue.object)).resourceIDs(ofType: kind.rawValue),
                      retained.isSubset(of: actual) else { return false }
            }
            for row in rows {
                if let parent = row["relationships"]?["subscription"]?["data"],
                   parent.resourceID(ofType: "subscriptions") != subscriptionID { return false }
            }
            for term in group.inline {
                let results = rows.filter { Self.rowMatches($0, term: term, kind: kind, defaultTrial: defaultTrial) }
                guard results.count == 1, case .string(let id)? = results.first?["id"], matched.insert(id).inserted else { return false }
                if kind == .price, let link = term["relationships"]?["additionalPriceTiers"] {
                    guard try await tiersMatch(link, priceID: id, reader: reader) else { return false }
                }
                if kind == .promotion, let prices = term["relationships"]?["prices"] {
                    guard try await CommerceChangeObservation.promotionalPriceIDsMatch(prices, offerID: id, reader: reader) else { return false }
                }
            }
        }
        return true
    }

    private func tiersMatch(_ link: JSONValue, priceID: String, reader: ProtectedAPIReader) async throws -> Bool {
        let type = "subscriptionPriceTiers"
        guard let ids = link["data"]?.resourceIDs(ofType: type) else { return false }
        let rows = try await reader.list("/v1/subscriptionPrices/{id}/additionalPriceTiers", id: priceID,
            type: type, filters: ["include": ["subscriptionPricePoint"]])
        guard rows.count == ids.count, let actual = JSONValue.array(rows.map(JSONValue.object)).resourceIDs(ofType: type) else { return false }
        var matched = ids.subtracting(tiers.keys)
        guard matched.isSubset(of: actual) else { return false }
        for id in ids {
            guard let tier = tiers[id] else { continue }
            let point = tier["relationships"]?["subscriptionPricePoint"]?["data"]?.resourceID(ofType: "subscriptionPricePoints")
            let results = rows.filter { row in
                row["attributes"]?["minQuantity"] == tier["attributes"]?["minQuantity"] &&
                    row["relationships"]?["subscriptionPricePoint"]?["data"]?.resourceID(ofType: "subscriptionPricePoints") == point
            }
            guard results.count == 1, case .string(let remote)? = results.first?["id"], matched.insert(remote).inserted else { return false }
        }
        return matched == actual
    }

    private static func inlineTerms(relationships: [String: JSONValue], terms: [JSONValue]) -> [Group]? {
        guard Set(relationships.keys).isSubset(of: Terms.allCases.map(\.relationship) + ["retentionMessage", "retentionMessageOffers"]) else { return nil }
        var groups: [Group] = []
        var count = 0
        for kind in Terms.allCases {
            guard let linkage = relationships[kind.relationship] else { continue }
            let resources = terms.filter { $0["type"] == .string(kind.rawValue) }
            guard let ids = linkage["data"]?.resourceIDs(ofType: kind.rawValue),
                  let inline = JSONValue.array(resources).resourceIDs(ofType: kind.rawValue),
                  inline.isSubset(of: ids) else { return nil }
            let retained = ids.subtracting(inline)
            guard retained.allSatisfy(PhasedReleasePolicyContext.validResourceID) else { return nil }
            groups.append(Group(kind: kind, inline: resources, retained: retained))
            count += resources.count
        }
        return !groups.isEmpty && count == terms.count ? groups : nil
    }

    private static func rowMatches(_ row: [String: JSONValue], term: JSONValue, kind: Terms, defaultTrial: DefaultTrialReceipt?) -> Bool {
        guard case .object(let attributes)? = row["attributes"], case .object(var requested)? = term["attributes"] else { return false }
        if let defaultTrial {
            guard kind == .offer, row["id"] == .string(defaultTrial.id), requested["offerMode"] == "FREE_TRIAL",
                  (requested["startDate"] ?? .null) == .null else { return false }
            requested["startDate"] = defaultTrial.startDate
        }
        for (key, value) in requested where key != "preserveCurrentPrice" {
            guard attributes[key] == value else { return false }
        }
        if kind == .promotion {
            guard case .string(let code)? = requested["offerCode"] else { return false }
            return !code.isEmpty
        }
        let wanted = term["relationships"], actual = row["relationships"]
        guard let territory = actual?["territory"]?["data"]?.resourceID(ofType: "territories") else { return false }
        if let requested = wanted?["territory"], requested["data"]?.resourceID(ofType: "territories") != territory { return false }
        if let requested = wanted?["subscriptionPricePoint"] {
            guard let point = requested["data"]?.resourceID(ofType: "subscriptionPricePoints"),
                  actual?["subscriptionPricePoint"]?["data"]?.resourceID(ofType: "subscriptionPricePoints") == point else { return false }
        } else {
            guard kind == .offer, wanted?["territory"] != nil, term["attributes"]?["offerMode"] == "FREE_TRIAL",
                  actual?["subscriptionPricePoint"] == nil || actual?["subscriptionPricePoint"]?["data"] == .null else { return false }
        }
        guard attributes["startDate"] == (requested["startDate"] ?? .null) else { return false }
        if kind == .price { return attributes["preserved"] == false }
        return attributes["endDate"] == (requested["endDate"] ?? .null)
    }
}
