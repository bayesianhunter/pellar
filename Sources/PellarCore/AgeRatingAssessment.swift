import Foundation

/// Content declarations remain owner decisions; this only checks answer shape and completeness.
public enum AgeRatingAssessment {
    public static let definitionsURL = "https://developer.apple.com/help/app-store-connect/reference/app-information/age-ratings-values-and-definitions/"
    public static let booleanFields: Set<String> = [
        "advertising", "ageAssurance", "gambling", "healthOrWellnessTopics", "lootBox",
        "messagingAndChat", "parentalControls", "socialMedia", "unrestrictedWebAccess", "userGeneratedContent",
    ]
    public static let frequencyFields: Set<String> = [
        "alcoholTobaccoOrDrugUseOrReferences", "contests", "gamblingSimulated", "gunsOrOtherWeapons",
        "horrorOrFearThemes", "matureOrSuggestiveThemes", "medicalOrTreatmentInformation",
        "profanityOrCrudeHumor", "sexualContentGraphicAndNudity", "sexualContentOrNudity",
        "violenceCartoonOrFantasy", "violenceRealistic", "violenceRealisticProlongedGraphicOrSadistic",
    ]
    public static let attributeFields = booleanFields.union(frequencyFields).union([
        "socialMediaAgeRestricted", "kidsAgeBand", "ageRatingOverride", "ageRatingOverrideV2",
        "developerAgeRatingInfoUrl", "gracRatingClassificationNumber", "koreaAgeRatingOverride",
    ])

    public static func issues(in answers: [String: JSONValue]) -> [String] {
        var required = booleanFields.union(frequencyFields)
        if answers["socialMedia"] == .bool(true) { required.insert("socialMediaAgeRestricted") }
        return required.sorted().compactMap { field in
            guard let value = answers[field], value != .null else { return "age_rating_unanswered." + field }
            let valid: Bool
            if frequencyFields.contains(field) {
                if case .string(let frequency) = value {
                    valid = ["NONE", "INFREQUENT_OR_MILD", "FREQUENT_OR_INTENSE", "INFREQUENT", "FREQUENT"].contains(frequency)
                } else { valid = false }
            } else if case .bool = value { valid = true } else { valid = false }
            return valid ? nil : "age_rating_invalid." + field
        }
    }
}
