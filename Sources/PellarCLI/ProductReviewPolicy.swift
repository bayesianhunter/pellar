import Foundation
import PellarASC
import PellarCore

/// Submission policy is reread at dispatch; metadata and screenshot grants have separate scopes.
enum ProductReviewPolicy {
    static func resolve(projectID: String?, registryDirectory: String?, appID: String?, bundleID: String?,
                        requiresSubmission: Bool) throws -> (String?, String?) {
        let target: ReleaseProjectDescriptor
        if let projectID {
            target = try ReleaseProjectRegistry.load(id: projectID, from: ReleaseProjectRegistry.directories(registryDirectory))
        } else {
            guard requiresSubmission else { return (nil, nil) }
            let directories = try ReleaseProjectRegistry.searchDirectories(registryDirectory)
            guard !directories.isEmpty else { return (nil, nil) }
            let matches = try ReleaseProjectRegistry.list(in: directories).filter { project in
                appID.map { project.ascAppID == $0 } == true || bundleID.map { project.expectedBundleIdentifier == $0 } == true
            }
            guard matches.count <= 1 else {
                throw OpsError(code: .configurationError, message: "Several configured projects match this product-review app; select the exact project before submitting.")
            }
            guard let matched = matches.first else { return (nil, nil) }
            target = matched
        }
        guard (target.ascAppID == nil || appID == nil || target.ascAppID == appID),
              bundleID == nil || target.expectedBundleIdentifier == bundleID else {
            throw OpsError(code: .configurationError, message: "Product review target differs from the selected project.")
        }
        if requiresSubmission, !target.releaseEnabled {
            throw OpsError(code: .configurationError, message: "Product review is blocked by the configured project release hold.",
                           details: ["projectID": .string(target.id), "releaseEnabled": false])
        }
        return (target.id, try CanonicalJSON.sha256(of: ReleaseProjectRegistry.json(target)))
    }

    struct Binding: Sendable {
        let projectID: String?
        let registryDirectory: String?
        let appID: String
        let bundleID: String
        let policySHA256: String?
        func validate() throws {
            let current = try ProductReviewPolicy.resolve(projectID: projectID, registryDirectory: registryDirectory,
                appID: appID, bundleID: bundleID, requiresSubmission: true)
            guard current.0 == projectID, current.1 == policySHA256 else {
                throw OpsError(code: .configurationError, message: "Product-review project policy changed before dispatch; prepare a new plan.")
            }
        }
    }
}

struct ProductReviewPolicyTransport: ASCTransporting {
    let base: any ASCTransporting
    let binding: ProductReviewPolicy.Binding
    func validate(_ request: ASCRequest) throws { try base.validate(request) }
    func send(_ request: ASCRequest) async throws -> ASCResponse {
        if request.method != "GET" { try binding.validate() }
        return try await base.send(request)
    }
}
