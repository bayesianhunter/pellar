import Foundation

public struct PPOIconSelection: Codable, Equatable, Sendable {
    public let name: String
    public let baselineName: String?
    public let identity: APICredentialIdentity
    public let projectID: String?
    public init(name: String, baselineName: String? = nil, identity: APICredentialIdentity, projectID: String? = nil) {
        self.name = name; self.baselineName = baselineName; self.identity = identity; self.projectID = projectID
    }
    public func validate() throws {
        _ = try identity.validated()
        guard projectID.map(AssetLibraryPlan.validID) ?? true else {
            throw OpsError(code: .configurationError, message: "Icon credential routing needs an exact project identity.")
        }
        for value in [name, baselineName].compactMap({ $0 }) {
            guard !value.isEmpty, value.utf8.count <= 255,
                  value == value.trimmingCharacters(in: .whitespacesAndNewlines),
                  !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
                throw OpsError(code: .configurationError, message: "Select an exact nonempty app icon name and baseline.")
            }
        }
    }
}
