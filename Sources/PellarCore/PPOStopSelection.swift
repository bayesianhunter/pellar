import Foundation

public struct PPOStopSelection: Codable, Equatable, Sendable {
    public static let operationID = "appStoreVersionExperimentsV2_updateInstance"
    public let startDate: String
    public let identity: APICredentialIdentity
    public let projectID: String?

    public init(startDate: String, identity: APICredentialIdentity, projectID: String? = nil) {
        self.startDate = startDate
        self.identity = identity
        self.projectID = projectID
    }

    func validate() throws {
        _ = try identity.validated()
        guard GrantWindow.timestamp(startDate) != nil, projectID.map(AssetLibraryPlan.validID) ?? true else {
            throw OpsError(code: .configurationError, message: "An experiment stop needs its observed start date and exact credential route.")
        }
    }

    package func ended(state: String, endDate: JSONValue?, at now: Date) -> Bool {
        guard let start = GrantWindow.timestamp(startDate), start <= now else { return false }
        if endDate == nil || endDate == .null { return ["STOPPED", "COMPLETED"].contains(state) }
        guard case .string(let value)? = endDate, let end = GrantWindow.timestamp(value),
              start <= end, end <= now else { return false }
        return ["APPROVED", "STOPPED", "COMPLETED"].contains(state)
    }
}
