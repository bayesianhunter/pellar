import ArgumentParser
import PellarASC
import PellarCore
import Foundation

/// Read-only, so release work checks what ASC actually exposes rather than local StoreKit fixtures.
public struct SubscriptionsCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "subscriptions",
        abstract: "Inspect subscription products and billing-plan availability.",
        subcommands: [SubscriptionsInspectCommand.self]
    )

    @OptionGroup public var global: GlobalOptions

    public init() {}
}

public struct SubscriptionsInspectCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "inspect",
        abstract: "Read subscription groups, products, and plan availability for one territory."
    )

    @OptionGroup public var global: GlobalOptions
    @OptionGroup public var credentials: ASCCredentialOptions

    @Option(name: .customLong("app"), help: "App Store Connect app ID.")
    public var appId: String

    @Option(
        name: .customLong("territory"),
        help: "Three-letter App Store territory ID, for example HKG."
    )
    public var territory: String

    public init() {}

    public func validate() throws {
        guard territory.count == 3,
              territory == territory.uppercased(),
              territory.allSatisfy(\.isLetter) else {
            throw ValidationError("--territory must be a three-letter uppercase App Store territory ID (for example HKG).")
        }
    }

    public func run() async throws {
        let client = try ASCCommandSupport.makeClient(credentials: credentials)
        let groups = try await client.listSubscriptionGroups(appID: appId)
        var subscriptionJSON: [JSONValue] = []
        var human: [String] = []

        for group in groups {
            let subscriptions = try await client.listSubscriptions(groupID: group.id)
            for subscription in subscriptions {
                let introductoryOffers = try await client.listSubscriptionIntroductoryOffers(
                    subscriptionID: subscription.id,
                    territory: territory
                )
                let prices = try await client.listSubscriptionPrices(
                    subscriptionID: subscription.id,
                    territory: territory
                )
                var pricePointValues: [String: String?] = [:]
                for pricePointID in Set(prices.compactMap {
                    $0.relationships?.subscriptionPricePoint?.data?.id
                }).sorted() {
                    let pricePoint = try await client.getSubscriptionPricePoint(id: pricePointID)
                    pricePointValues[pricePointID] = pricePoint.attributes?.customerPrice
                }
                let currentPriceIDs = Self.currentPriceIDs(prices, today: Self.todayUTC())
                let availabilities = try await client.listPlanAvailabilities(
                    subscriptionID: subscription.id
                )
                func priceFields(_ price: ASCSubscriptionPriceResource) -> [String: JSONValue] {
                    let point = price.relationships?.subscriptionPricePoint?.data?.id
                    return [
                        "id": .string(price.id),
                        "startDate": price.attributes?.startDate.map(JSONValue.string) ?? .null,
                        "preserved": price.attributes?.preserved.map(JSONValue.bool) ?? .null,
                        "pricePointId": point.map(JSONValue.string) ?? .null,
                        "customerPrice": point.flatMap { pricePointValues[$0] ?? nil }.map(JSONValue.string) ?? .null,
                    ]
                }
                let product = subscription.attributes?.productId ?? subscription.id
                let plans = Set(availabilities.compactMap { $0.attributes?.planType })
                let unmatchedPrices = prices.filter { price in
                    guard let plan = price.attributes?.planType else { return true }
                    return !plans.contains(plan)
                }.map { price in
                    var fields = priceFields(price)
                    let plan = price.attributes?.planType
                    fields["planType"] = plan.map(JSONValue.string) ?? .null
                    let point = price.relationships?.subscriptionPricePoint?.data?.id
                    let amount = point.flatMap { pricePointValues[$0] ?? nil } ?? "price-unavailable"
                    human.append("\(product)  \(plan ?? "-")  no matching availability  \(territory)  \(amount)")
                    return JSONValue.object(fields)
                }
                if availabilities.isEmpty && prices.isEmpty {
                    human.append("\(product)  \(territory)  no plan availability or prices returned")
                }
                var planJSON: [JSONValue] = []

                for availability in availabilities {
                    let territories = try await client.listAvailableTerritories(
                        planAvailabilityID: availability.id
                    )
                    let matched = territories.first { $0.id == territory }
                    let planType = availability.attributes?.planType
                    let planPrices = prices.filter { planType != nil && $0.attributes?.planType == planType }
                    let priceJSON = planPrices.map { price in
                        var fields = priceFields(price)
                        fields["isEffectiveNow"] = .bool(currentPriceIDs.contains(price.id))
                        return JSONValue.object(fields)
                    }
                    planJSON.append(.object([
                        "id": .string(availability.id),
                        "planType": planType.map(JSONValue.string) ?? .null,
                        "availableInTerritory": .bool(matched != nil),
                        "availableInNewTerritories": availability.attributes?.availableInNewTerritories.map(JSONValue.bool) ?? .null,
                        "currency": matched?.attributes?.currency.map(JSONValue.string) ?? .null,
                        "prices": .array(priceJSON),
                    ]))
                    let effectivePrice = planPrices.first { currentPriceIDs.contains($0.id) }
                        .flatMap { $0.relationships?.subscriptionPricePoint?.data?.id }
                        .flatMap { pricePointValues[$0] ?? nil }
                    human.append([
                        product,
                        planType ?? "-",
                        matched == nil ? "unavailable" : "available",
                        territory,
                        matched?.attributes?.currency ?? "-",
                        effectivePrice ?? "price-unavailable",
                    ].joined(separator: "  "))
                }

                subscriptionJSON.append(.object([
                    "id": .string(subscription.id),
                    "groupId": .string(group.id),
                    "groupReferenceName": group.attributes?.referenceName.map(JSONValue.string) ?? .null,
                    "name": subscription.attributes?.name.map(JSONValue.string) ?? .null,
                    "productId": subscription.attributes?.productId.map(JSONValue.string) ?? .null,
                    "state": subscription.attributes?.state.map(JSONValue.string) ?? .null,
                    "subscriptionPeriod": subscription.attributes?.subscriptionPeriod.map(JSONValue.string) ?? .null,
                    "familySharable": subscription.attributes?.familySharable.map(JSONValue.bool) ?? .null,
                    "groupLevel": subscription.attributes?.groupLevel.map(JSONValue.int) ?? .null,
                    "marketSettings": subscription.attributes?.marketSettings.map { .array($0.map(JSONValue.string)) } ?? .null,
                    "multiSeatStatus": subscription.attributes?.multiSeatStatus.map(JSONValue.string) ?? .null,
                    "introductoryOffers": .array(introductoryOffers.map { offer in
                        .object([
                            "id": .string(offer.id),
                            "attributes": offer.attributes.map(JSONValue.object) ?? .null,
                            "relationships": offer.relationships.map(JSONValue.object) ?? .null,
                        ])
                    }),
                    "plans": .array(planJSON),
                    "unmatchedPrices": .array(unmatchedPrices),
                ]))
            }
        }

        ASCCommandSupport.emit(
            subcommand: "subscriptions inspect",
            data: [
                "appId": .string(appId),
                "territory": .string(territory),
                "subscriptions": .array(subscriptionJSON),
            ],
            human: human.isEmpty ? ["No subscriptions returned for app \(appId)."] : human
        )
    }

    /// The latest entry per plan type whose start date is not in the future; a nil start date
    /// is Apple's baseline entry and sorts first.
    static func currentPriceIDs(
        _ prices: [ASCSubscriptionPriceResource],
        today: String
    ) -> Set<String> {
        let eligible = prices.filter { price in
            guard let startDate = price.attributes?.startDate else { return true }
            return startDate <= today
        }
        let grouped = Dictionary(grouping: eligible) { $0.attributes?.planType ?? "UNKNOWN" }
        return Set(grouped.values.compactMap { entries in
            entries.max {
                ($0.attributes?.startDate ?? "") < ($1.attributes?.startDate ?? "")
            }?.id
        })
    }

    static func todayUTC() -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: Date())
    }
}
