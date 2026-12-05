import Foundation
import PellarASC
import PellarCore

public struct AppStoreSettingsSnapshot: Codable, Equatable, Sendable {
    public struct Listing: Codable, Equatable, Sendable {
        public let id: String
        public let locale: String
        public let name: String?
        public let subtitle: String?
        public let privacyPolicyURL: String?
    }
    public struct TerritoryRating: Codable, Equatable, Sendable {
        public let id: String
        public let territory: String
        public let rating: String
    }
    public let appInfoID: String
    public let listings: [Listing]
    public let ageRatingDeclarationID: String
    public let ageRatingAnswers: [String: JSONValue]
    public let territoryAgeRatings: [TerritoryRating]

    public init(appInfoID: String, localizations: [ASCAppInfoLocalizationResource],
                declaration: ASCAgeRatingDeclarationResource, ratings: [ASCTerritoryAgeRatingResource]) throws {
        var locales: Set<String> = []
        self.listings = try localizations.map { row in
            guard let locale = row.attributes?.locale, !locale.isEmpty, locales.insert(locale).inserted else {
                throw OpsError(code: .remoteStateError, message: "App listing locales are missing or ambiguous.")
            }
            return Listing(id: row.id, locale: locale, name: row.attributes?.name,
                           subtitle: row.attributes?.subtitle, privacyPolicyURL: row.attributes?.privacyPolicyUrl)
        }.sorted { ($0.locale, $0.id) < ($1.locale, $1.id) }
        var territories: Set<String> = []
        self.territoryAgeRatings = try ratings.map { row in
            guard let territory = row.relationships?.territory?.data?.id, !territory.isEmpty,
                  let rating = row.attributes?.appStoreAgeRating, !rating.isEmpty,
                  territories.insert(territory).inserted else {
                throw OpsError(code: .remoteStateError, message: "Territory age ratings are incomplete or ambiguous.")
            }
            return TerritoryRating(id: row.id, territory: territory, rating: rating)
        }.sorted { ($0.territory, $0.id) < ($1.territory, $1.id) }
        self.appInfoID = appInfoID
        self.ageRatingDeclarationID = declaration.id
        self.ageRatingAnswers = declaration.attributes ?? [:]
    }

    public func blockers() -> [String] {
        var issues = AgeRatingAssessment.issues(in: ageRatingAnswers)
        if territoryAgeRatings.isEmpty { issues.append("territory_age_ratings_missing") }
        if listings.isEmpty { issues.append("app_listing_localizations_missing") }
        for listing in listings where listing.name?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true {
            issues.append("app_listing_name_missing." + listing.locale)
        }
        return issues.sorted()
    }

    public func canonicalHash() throws -> String { try CanonicalJSON.sha256(of: self) }

    public func manifest() throws -> JSONValue {
        .object([
            "observed": .object(try CanonicalJSON.object(from: self)),
            "verificationScope": .string("public_api_only; content accuracy requires owner review"),
            "ageRatingDefinitionsURL": .string(AgeRatingAssessment.definitionsURL),
            "portalOnlyChecks": .array([.object([
                "setting": .string("regulatedMedicalDeviceStatus"),
                "status": .string("not_verified_by_public_api"),
                "action": .string("Owner must assess applicability and confirm the declaration in App Store Connect; questionnaire completion does not prove it."),
                "source": .string("https://developer.apple.com/help/app-store-connect/manage-app-information/declare-regulated-medical-device-status"),
            ])]),
        ])
    }
}
