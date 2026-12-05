import Foundation
import Testing
import PellarASC
import PellarCore
@testable import PellarExecution

@Suite("App settings evidence completeness")
struct AppStoreSettingsSnapshotTests {
    @Test("empty listings and ratings cannot pass readiness")
    func emptyEvidence() throws {
        let declaration = try AppStoreFixtures.resource(ASCAgeRatingDeclarationResource.self, #"{"data":{"id":"age-1","attributes":{}}}"#)
        let snapshot = try AppStoreSettingsSnapshot(appInfoID: "info-1", localizations: [], declaration: declaration, ratings: [])
        #expect(snapshot.blockers().contains("app_listing_localizations_missing"))
        #expect(snapshot.blockers().contains("territory_age_ratings_missing"))
        #expect(snapshot.blockers().contains("age_rating_unanswered.socialMedia"))
    }

    @Test("missing territory linkage and duplicate territory ratings are not positive proof")
    func incompleteRatings() throws {
        let declaration = try AppStoreFixtures.resource(ASCAgeRatingDeclarationResource.self, #"{"data":{"id":"age-1"}}"#)
        let unlinked = try AppStoreFixtures.resource(ASCTerritoryAgeRatingResource.self, #"{"data":{"id":"rating-1","attributes":{"appStoreAgeRating":"NINE_PLUS"}}}"#)
        #expect(throws: OpsError.self) {
            try AppStoreSettingsSnapshot(appInfoID: "info-1", localizations: [], declaration: declaration, ratings: [unlinked])
        }
        let linked = try AppStoreFixtures.resource(ASCTerritoryAgeRatingResource.self,
            #"{"data":{"id":"rating-1","attributes":{"appStoreAgeRating":"NINE_PLUS"},"relationships":{"territory":{"data":{"id":"USA"}}}}}"#)
        #expect(throws: OpsError.self) {
            try AppStoreSettingsSnapshot(appInfoID: "info-1", localizations: [], declaration: declaration, ratings: [linked, linked])
        }
    }
}
