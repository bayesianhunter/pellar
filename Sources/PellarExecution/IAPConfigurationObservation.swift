import PellarASC
import PellarCore

enum IAPConfigurationObservation {
    static func matches(input: APIOperationInput, transport: any ASCTransporting, catalog: OfficialAPICatalog) async throws -> Bool {
        guard let operation = ProductConfiguration(input: input), let data = input.body?["data"],
              let relationships = data["relationships"] else { return false }
        let reader = try ProtectedAPIReader(transport: transport, catalog: catalog, requirePageEvidence: true)
        switch operation {
        case .iapAvailability:
            guard let purchase = relationships["inAppPurchase"]?["data"]?.resourceID(ofType: "inAppPurchases"),
                  case .bool(let future)? = data["attributes"]?["availableInNewTerritories"],
                  let wanted = relationships["availableTerritories"]?["data"]?.resourceIDs(ofType: "territories") else { return false }
            let availability = try await reader.one("/v2/inAppPurchases/{id}/inAppPurchaseAvailability",
                id: purchase, type: "inAppPurchaseAvailabilities", expectedID: nil)
            guard availability["attributes"]?["availableInNewTerritories"] == .bool(future),
                  case .string(let id)? = availability["id"] else { return false }
            let territories = try await reader.list("/v1/inAppPurchaseAvailabilities/{id}/availableTerritories", id: id, type: "territories")
            return JSONValue.array(territories.map(JSONValue.object)).resourceIDs(ofType: "territories") == wanted
        case .appPriceSchedule, .iapPriceSchedule:
            let app = operation == .appPriceSchedule
            let parent = app ? "app" : "inAppPurchase"
            let priceType = parent + "Prices", pointName = parent + "PricePoint", scheduleType = parent + "PriceSchedules"
            guard data["type"] == .string(scheduleType),
                  let parentID = relationships[parent]?["data"]?.resourceID(ofType: parent + "s"),
                  let base = relationships["baseTerritory"]?["data"]?.resourceID(ofType: "territories"),
                  var existing = relationships["manualPrices"]?["data"]?.resourceIDs(ofType: priceType),
                  case .array(let included) = input.body?["included"] ?? .array([]) else { return false }
            // Apple replaces inline IDs. Match those rows by their point and dates, and retained rows by ID.
            var prices: [Price] = []
            for item in included {
                if item.resourceID(ofType: "territories") == base { continue }
                guard let id = item.resourceID(ofType: priceType), existing.remove(id) != nil,
                      let price = Price(item, pointName: pointName, purchase: app ? nil : parentID),
                      !prices.contains(price) else { return false }
                prices.append(price)
            }
            let schedule = try await reader.one(app ? "/v1/apps/{id}/appPriceSchedule" : "/v2/inAppPurchases/{id}/iapPriceSchedule",
                id: parentID, type: scheduleType, include: app ? ["app", "baseTerritory"] : ["baseTerritory"], expectedID: nil)
            guard !app || schedule["relationships"]?["app"]?["data"]?.resourceID(ofType: "apps") == parentID,
                  schedule["relationships"]?["baseTerritory"]?["data"]?.resourceID(ofType: "territories") == base,
                  case .string(let id)? = schedule["id"] else { return false }
            let rows = try await reader.list("/v1/" + scheduleType + "/{id}/manualPrices", id: id,
                type: priceType, filters: ["include": [.string(pointName), "territory"]])
            guard rows.count == prices.count + existing.count else { return false }
            if rows.isEmpty { return existing.isEmpty && prices.isEmpty }
            var hasBase = false
            for row in rows {
                guard let territory = row["relationships"]?["territory"]?["data"]?.resourceID(ofType: "territories"),
                      (row["attributes"]?["manual"] ?? true) == true, case .string(let id)? = row["id"] else { return false }
                if territory == base { hasBase = true }
                if existing.remove(id) != nil { continue }
                guard let index = prices.firstIndex(where: { $0.rowMatches(row, pointName: pointName) }) else { return false }
                prices.remove(at: index)
            }
            return hasBase && existing.isEmpty && prices.isEmpty
        default: return false
        }
    }

    private struct Price: Equatable {
        let point: String
        let start: JSONValue
        let end: JSONValue

        init?(_ item: JSONValue, pointName: String, purchase: String?) {
            guard let relationships = item["relationships"],
                  let point = relationships[pointName]?["data"]?.resourceID(ofType: pointName + "s") else { return nil }
            if let link = relationships["inAppPurchaseV2"] {
                guard let purchase, link["data"]?.resourceID(ofType: "inAppPurchases") == purchase else { return nil }
            }
            self.point = point
            start = item["attributes"]?["startDate"] ?? .null
            end = item["attributes"]?["endDate"] ?? .null
        }

        func rowMatches(_ row: [String: JSONValue], pointName: String) -> Bool {
            row["relationships"]?[pointName]?["data"]?.resourceID(ofType: pointName + "s") == point &&
                row["attributes"]?["startDate"] == start && row["attributes"]?["endDate"] == end
        }
    }
}
