import PellarASC
import PellarCore
import Foundation

public protocol ReviewSecretProviding: Sendable {
    func reviewAccount(
        for locator: ReleasePlan.TestFlightIntent.ReviewAccess.RuntimeLoginLocator
    ) async throws -> (name: String, password: String)
}

public struct UserAuthorization: Equatable, Sendable {
    public enum Action: String, Sendable {
        case assignBetaGroups = "assign_beta_groups"
        case syncBetaReviewMetadata = "sync_beta_review_metadata"
        case submitBetaReview = "submit_beta_review"
    }

    public let authorizationID: String
    public let action: Action
    public let planHash: String
    public let buildUploadID: String
    public let buildID: String
    public let targetIDs: [String]
    public let metadataSHA256: String?
    public let authorizedAt: String

    public init(
        authorizationID: String,
        action: Action,
        planHash: String,
        buildUploadID: String,
        buildID: String,
        targetIDs: [String],
        metadataSHA256: String? = nil,
        authorizedAt: String
    ) {
        self.authorizationID = authorizationID
        self.action = action
        self.planHash = planHash
        self.buildUploadID = buildUploadID
        self.buildID = buildID
        self.targetIDs = targetIDs
        self.metadataSHA256 = metadataSHA256
        self.authorizedAt = authorizedAt
    }

    public func validate(
        action expectedAction: Action,
        plan: ReleasePlan,
        buildUploadID expectedBuildUploadID: String,
        buildID expectedBuildID: String,
        targetIDs expectedTargetIDs: [String],
        metadataSHA256 expectedMetadataSHA256: String? = nil
    ) throws {
        var issues: [String] = []
        if authorizationID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            issues.append("user authorization ID is required")
        }
        if authorizedAt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            issues.append("user authorization timestamp is required")
        }
        if action != expectedAction { issues.append("user authorization action mismatch") }
        if planHash != plan.planHash { issues.append("user authorization plan hash mismatch") }
        if buildUploadID != expectedBuildUploadID {
            issues.append("user authorization Build Upload ID mismatch")
        }
        if buildID != expectedBuildID { issues.append("user authorization build ID mismatch") }
        if targetIDs != targetIDs.sorted() || Set(targetIDs).count != targetIDs.count {
            issues.append("user authorization target IDs are not canonical")
        }
        if targetIDs != expectedTargetIDs.sorted() {
            issues.append("user authorization target IDs mismatch")
        }
        if metadataSHA256 != expectedMetadataSHA256 {
            issues.append("user authorization review metadata hash mismatch")
        }
        guard issues.isEmpty else { throw ReleasePlanValidationError(issues: issues) }
    }
}

struct ExactTestFlightBuild: Sendable {
    let buildUploadID: String
    let buildID: String
    let build: ASCBuildResource
    let evidence: [String: JSONValue]
}

enum TestFlightBuildResolver {
    /// The build this run is about, from the attempt if one is in flight, else
    /// from the nearest predecessor that sealed both halves together.
    static func resolve(
        client: any TestFlightASCClienting,
        plan: ReleasePlan,
        context: ReleaseObservationContext
    ) async throws -> ExactTestFlightBuild {
        let keys = [ReleaseEvidenceKey.buildUploadID, ReleaseEvidenceKey.remoteBuildID]
        var uploadID: String?
        var buildID: String?
        if case .string(let value)? = context.attemptEvidence[ReleaseEvidenceKey.buildUploadID] { uploadID = value }
        if case .string(let value)? = context.attemptEvidence[ReleaseEvidenceKey.remoteBuildID] { buildID = value }
        if uploadID == nil || buildID == nil, let fact = context.sealed.nearestTuple(keys) {
            uploadID = uploadID ?? fact[ReleaseEvidenceKey.buildUploadID]
            buildID = buildID ?? fact[ReleaseEvidenceKey.remoteBuildID]
        }
        guard let uploadID, let buildID else {
            throw OpsError(
                code: .remoteStateError,
                message: "TestFlight requires journal-trusted exact Build Upload and build IDs."
            )
        }
        return try await resolve(
            client: client, plan: plan, buildUploadID: uploadID, buildID: buildID
        )
    }

    /// Resolves from an identity the caller already holds.
    static func resolve(
        client: any TestFlightASCClienting,
        plan: ReleasePlan,
        buildUploadID: String,
        buildID: String
    ) async throws -> ExactTestFlightBuild {
        guard PhasedReleasePolicyContext.validResourceID(buildUploadID),
            PhasedReleasePolicyContext.validResourceID(buildID) else {
            throw OpsError(code: .remoteStateError, message: "Invalid exact Build Upload or build ID.")
        }
        let upload = try await client.getBuildUpload(id: buildUploadID)
        guard upload.id == buildUploadID, upload.relationships?.build?.data?.type == "builds",
            upload.relationships?.build?.data?.id == buildID,
            upload.attributes?.cfBundleShortVersionString == plan.release.marketingVersion,
            upload.attributes?.cfBundleVersion == plan.release.build,
            upload.attributes?.platform == "IOS"
        else {
            throw OpsError(
                code: .remoteStateError,
                message: "Exact Build Upload relationship or immutable release identity mismatched."
            )
        }
        let build = try await client.getBuild(id: buildID)
        guard build.id == buildID, build.attributes?.version == plan.release.build else {
            throw OpsError(code: .remoteStateError, message: "Exact build number mismatched the plan.")
        }
        var evidence: [String: JSONValue] = [:]
        evidence[ReleaseEvidenceKey.buildUploadID] = .string(buildUploadID)
        evidence[ReleaseEvidenceKey.remoteBuildID] = .string(buildID)
        evidence["processing_state"] = build.attributes?.processingState.map(JSONValue.string) ?? .null
        evidence["expired"] = .bool(build.attributes?.expired == true)
        return ExactTestFlightBuild(
            buildUploadID: buildUploadID, buildID: buildID, build: build, evidence: evidence
        )
    }
}

func deferredRateLimit(
    _ error: OpsError,
    operation: String
) -> ReleaseStepApplication {
    return .init(
        state: .deferred,
        evidence: ReleaseRateLimit.journalEvidence(for: error),
        message: "\(operation) was rate limited before ASC accepted this request.",
        retryAfterSeconds: ReleaseRateLimit.delay(error),
        recoverySuggestion: "Wait for the recorded delay, observe the exact TestFlight state, then retry only with the same current authorization."
    )
}
