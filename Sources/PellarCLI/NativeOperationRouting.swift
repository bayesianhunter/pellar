import Foundation
import PellarASC
import PellarCore

/// Resolves each native ASC request against the same locked operation map as the generic CLI.
struct NativeOperationRouting: ASCTransporting {
    private struct Selection: Sendable {
        let flags: ASCCredentialFlags
        let identity: APICredentialIdentity
        let profile: String?
        var binding: JSONValue { identity.json }
    }
    private struct Endpoint: Sendable {
        let id: String
        let components: [Substring]
    }
    private static let index = Result {
        try Dictionary(grouping: OfficialAPICatalog.bundled().operations, by: {
            $0.method + "/" + $0.path.split(separator: "/").prefix(2).joined(separator: "/")
        }).mapValues { operations in
            operations.map { Endpoint(id: $0.operationID, components: $0.path.split(separator: "/")) }
        }
    }
    private actor Signers {
        private var transports: [(APICredentialIdentity, URLSessionASCTransport)] = []

        func transport(_ selected: Selection) throws -> any ASCTransporting {
            if let cached = transports.first(where: { $0.0 == selected.identity }) { return cached.1 }
            let signer = try ASCCredentialsResolver.resolve(flags: selected.flags)
            guard signer.identity == selected.identity else {
                throw OpsError(code: .configurationError, message: "Signing identity changed before dispatch.")
            }
            let transport = URLSessionASCTransport(tokenProvider: ASCTokenProvider(credentials: signer))
            transports.append((selected.identity, transport))
            return transport
        }
    }

    private let signers = Signers()
    private let app: String?
    private let lockedIdentity: APICredentialIdentity?
    private let fallback: Result<Selection, Error>
    private let routes: [String: Result<Selection, Error>]
    private let fallbackLabel: String?
    private let labels: [String: String]
    private let getRoutes: Set<String>
    private let endpoints: [String: [Endpoint]]

    init(credentials: ASCCredentialOptions, project: String?, app: String?, fallbackCapability: KeyCapability? = nil, lockedIdentity: APICredentialIdentity? = nil) throws {
        self.app = app; self.lockedIdentity = lockedIdentity
        let config = try LocalConfiguration.loadIfPresent()?.configuration
        let configured = (config?.capabilityProfiles ?? [:]).merging(
            project.flatMap { config?.projects[$0]?.capabilityProfiles } ?? [:]) { _, specific in specific }
        func selection(_ capability: KeyCapability?) -> Result<Selection, Error> {
            Result {
                let flags = try credentials.flags(project: project, capability: capability)
                let identity = try ASCCredentialsResolver.identity(flags: flags)
                let name = config?.credentialProfileName(explicit: credentials.profile, project: project, capability: capability)
                let matched = flags.localProfile.map { $0.identity == identity } == true
                return Selection(flags: flags, identity: identity, profile: matched ? name : nil)
            }
        }
        fallback = selection(fallbackCapability)
        fallbackLabel = fallbackCapability.flatMap { configured[$0] }
        let exact = configured.filter { $0.key != .analyticsReports }
        routes = Dictionary(uniqueKeysWithValues: exact.keys.map { ($0.rawValue, selection($0)) })
        labels = Dictionary(uniqueKeysWithValues: exact.map { ($0.key.rawValue, $0.value) })
        endpoints = try Self.index.get()
        getRoutes = Set(endpoints.filter { $0.key.hasPrefix("GET/") }.values.flatMap { $0.map(\.id) }).intersection(labels.keys)
    }

    func validateProductReviewRoutes(action: ProductPageAction, identity: APICredentialIdentity) throws {
        let resourceNames: Set<String> = ["inAppPurchases", "subscriptions", "subscriptionGroups", "inAppPurchaseVersions", "subscriptionVersions", "subscriptionGroupVersions", "inAppPurchaseAvailabilities", "subscriptionAvailabilities", "inAppPurchasePriceSchedules", "inAppPurchaseAppStoreReviewScreenshots", "subscriptionAppStoreReviewScreenshots", "reviewSubmissions", "reviewSubmissionItems"]
        let commonAppReads: Set<String> = ["appStoreVersions", "inAppPurchasesV2", "subscriptionGroups", "reviewSubmissions"]
        let catalog = try OfficialAPICatalog.bundled()
        let required = catalog.operations.filter { operation in
            let parts = operation.path.split(separator: "/").map(String.init)
            guard parts.count >= 2 else { return false }
            if operation.method == "GET" {
                if resourceNames.contains(parts[1]) { return true }
                return parts[1] == "apps" && (parts.count == 3 || (parts.count == 4 && commonAppReads.contains(parts[3])))
            }
            switch action {
            case .submitProductVersions:
                return (parts[1] == "reviewSubmissions" && ["POST", "PATCH"].contains(operation.method))
                    || (parts[1] == "reviewSubmissionItems" && operation.method == "POST")
            case .uploadProductReviewScreenshot:
                return ["inAppPurchaseAppStoreReviewScreenshots", "subscriptionAppStoreReviewScreenshots"].contains(parts[1]) && ["POST", "PATCH"].contains(operation.method)
            default: return false
            }
        }
        for operation in required {
            let selected = try (routes[operation.operationID] ?? fallback).get()
            guard selected.identity == identity else {
                throw OpsError(code: .configurationError, message: "Product-review operation routes select conflicting credential identities. Choose one explicit profile for this exact workflow.",
                    details: ["operationID": .string(operation.operationID), "expectedIdentity": identity.json, "selectedIdentity": selected.identity.json,
                              "configuredProfile": selected.profile.map(JSONValue.string) ?? .null])
            }
        }
    }

    func binding(for kind: ReleasePlan.StepKind) -> JSONValue {
        let operations: [String]
        switch kind {
        case .archive, .export, .validateArtifact: return .null
        case .upload: operations = ["buildUploads_createInstance", "buildUploadFiles_createInstance", "buildUploadFiles_updateInstance"]
        case .distributeTestFlight: operations = ["betaGroups_builds_createToManyRelationship", "builds_betaGroups_createToManyRelationship"]
        case .syncBetaReviewMetadata: operations = ["betaAppReviewDetails_updateInstance", "betaBuildLocalizations_createInstance", "betaBuildLocalizations_updateInstance"]
        case .submitBetaReview: operations = ["betaAppReviewSubmissions_createInstance"]
        case .createAppStoreVersion: operations = ["appStoreVersions_createInstance"]
        case .bindAppStoreBuild: operations = ["appStoreVersions_build_updateToOneRelationship", "appStoreVersions_updateInstance"]
        case .setAppStoreReleaseSchedule: operations = ["appStoreVersions_updateInstance"]
        case .syncAppStoreLocalizations: operations = ["appStoreVersionLocalizations_createInstance", "appStoreVersionLocalizations_updateInstance"]
        case .syncAppStoreListing: operations = ["appInfoLocalizations_createInstance", "appInfoLocalizations_updateInstance"]
        case .syncAppStoreReviewDetail: operations = ["appStoreReviewDetails_createInstance", "appStoreReviewDetails_updateInstance"]
        case .setExportCompliance: operations = ["builds_updateInstance"]
        case .syncAppStoreScreenshots: operations = ["appScreenshots_deleteInstance", "appScreenshotSets_createInstance", "appScreenshots_createInstance", "appScreenshots_updateInstance"]
        case .configurePhasedRelease: operations = ["appStoreVersionPhasedReleases_createInstance", "appStoreVersionPhasedReleases_updateInstance", "appStoreVersionPhasedReleases_deleteInstance"]
        case .cancelBlockingReviewSubmission, .submitAppStoreReview: operations = ["reviewSubmissions_updateInstance"]
        case .createAppStoreReviewSubmission: operations = ["reviewSubmissions_createInstance"]
        case .addAppStoreReviewSubmissionItem: operations = ["reviewSubmissionItems_createInstance", "reviewSubmissionItems_updateInstance"]
        case .requestAppStoreRelease: operations = ["appStoreVersionReleaseRequests_createInstance"]
        case .adoptPredecessorBuild, .adoptRemoteBuild, .waitForBuildProcessing, .checkAppStoreReadiness, .monitorAppStoreRelease, .monitorAppStoreReview: operations = []
        }
        let base = (try? fallback.get().binding) ?? .null
        var bindings: [String: JSONValue] = [:]
        for id in getRoutes.union(operations) {
            if let route = routes[id] {
                let identity = (try? route.get().binding) ?? .null
                if identity != base { bindings[id] = identity }
            }
        }
        return .object(["default": base, "operations": .object(bindings)])
    }

    func validate(_ request: ASCRequest) throws { _ = try route(request) }

    /// The locked operation and signer for this request, checked against the sealed identity.
    private func route(_ request: ASCRequest) throws -> (endpoint: Endpoint, selected: Selection) {
        let parts = request.path.split(separator: "/")
        let key = request.method + "/" + parts.prefix(2).joined(separator: "/")
        let candidates = (endpoints[key] ?? []).filter { endpoint in
            endpoint.components.count == parts.count && zip(endpoint.components, parts).allSatisfy { pattern, actual in
                pattern == actual || (pattern.first == "{" && pattern.last == "}")
            }
        }
        guard candidates.count == 1, let endpoint = candidates.first else {
            throw OpsError(code: .configurationError, message: "Cannot identify the locked ASC operation for this request.")
        }
        let selected = try (routes[endpoint.id] ?? fallback).get()
        if let lockedIdentity, selected.identity != lockedIdentity {
            throw OpsError(code: .configurationError, message: "Configured operation route conflicts with the sealed signer; no identity was switched. Choose the sealed identity's profile with --profile or correct the route.",
                details: ["operationID": .string(endpoint.id), "expectedIdentity": lockedIdentity.json, "selectedIdentity": selected.identity.json])
        }
        return (endpoint, selected)
    }

    func send(_ request: ASCRequest) async throws -> ASCResponse {
        let (endpoint, selected) = try route(request)
        let parts = request.path.split(separator: "/")
        let transport: any ASCTransporting
        if let wire = ASCOverrides.transport { transport = wire }
        else { transport = try await signers.transport(selected) }
        let scope = app ?? ((parts.count >= 3 && parts[1] == "apps") ? String(parts[2]) : nil)
        let access = OperationAccessTransport(base: transport, operation: endpoint.id, method: request.method,
            path: request.path, app: scope, identity: selected.identity)
        let response = try await access.send(request)
        guard response.statusCode != 403 else {
            let profile = selected.profile ?? selected.identity.keyID
            let denial = ASCClient.classify(response, path: request.path)
            var details = denial.details ?? [:]
            details["operationID"] = .string(endpoint.id)
            details["keyID"] = .string(selected.identity.keyID)
            details["selectedProfile"] = selected.profile.map(JSONValue.string) ?? .null
            details["configuredRoute"] = (labels[endpoint.id] ?? fallbackLabel).map(JSONValue.string) ?? .null
            let remedy = endpoint.id == "analyticsReportRequests_createInstance"
                ? "Creating the first Analytics request may require Admin access." : "The identity needs access to this operation on the target resource."
            throw OpsError(code: denial.code, message: "ASC denied \(endpoint.id) for \(profile). \(remedy) Ask the team administrator for access, add an authorized key, or choose its profile with --profile or a capability route.", details: details)
        }
        return response
    }
}
