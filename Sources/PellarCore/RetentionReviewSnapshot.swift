import Foundation

public struct RetentionReviewSnapshot: Codable, Equatable, Sendable {
    public let messageID: String
    public let versionID: String
    public let facts: [String: JSONValue]
    public let submissionID: String?
    public let itemID: String?

    public init(messageID: String, versionID: String, facts: [String: JSONValue],
                submissionID: String? = nil, itemID: String? = nil) {
        self.messageID = messageID; self.versionID = versionID; self.facts = facts
        self.submissionID = submissionID; self.itemID = itemID
    }
    public func validate() throws {
        guard AssetLibraryPlan.validID(messageID), AssetLibraryPlan.validID(versionID),
              Set(facts.keys) == ["app", "message", "localizations", "subscriptions", "placement"],
              (submissionID == nil) == (itemID == nil),
              submissionID.map(AssetLibraryPlan.validID) ?? true,
              itemID.map(AssetLibraryPlan.validID) ?? true,
              case .array(let copy)? = facts["localizations"], !copy.isEmpty else {
            throw OpsError(code: .configurationError, message: "Retention review needs complete sealed content and exact recovery IDs.")
        }
    }
}
