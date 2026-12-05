import CryptoKit
import CoreFoundation
import Foundation
public enum BetaReviewEvidence {
    /// App Store Connect returns `submittedDate: null` for some Beta App Review
    /// submissions, including `APPROVED` ones. This marker records that absence;
    /// never parse it as a date.
    public static let submittedDateNotReported = "not_reported_by_asc"
}

public enum ReleaseArtifactExecutionPath: String, Codable, CaseIterable, Sendable {
    case cleanBuild = "clean_build"
    case prebuiltAdoption = "prebuilt_adoption"
}

/// Actual exported artifact identity bound in append-only journal evidence at
/// `validate-artifact`. The plan deliberately does not contain this SHA-256:
/// non-deterministic archive/export output cannot be predicted safely.
public struct ReleaseArtifactFingerprint: Codable, Equatable, Sendable {
    public static let evidenceKeys: [String] = [
        "artifact_path", "artifact_sha256", "source_commit", "bundle_id",
        "marketing_version", "build", "plan_hash",
    ]

    public let path: String
    public let sha256: String
    public let sourceCommit: String
    public let bundleIdentifier: String
    public let marketingVersion: String
    public let build: String
    public let planHash: String

    public init(
        path: String,
        sha256: String,
        sourceCommit: String,
        bundleIdentifier: String,
        marketingVersion: String,
        build: String,
        planHash: String
    ) {
        self.path = path
        self.sha256 = sha256
        self.sourceCommit = sourceCommit
        self.bundleIdentifier = bundleIdentifier
        self.marketingVersion = marketingVersion
        self.build = build
        self.planHash = planHash
    }

    public init(evidence: [String: JSONValue]) throws {
        func string(_ key: String) throws -> String {
            guard case .string(let value)? = evidence[key] else {
                throw ReleasePlanValidationError(issues: [
                    "artifact fingerprint evidence requires string \(key)"
                ])
            }
            return value
        }
        self.init(
            path: try string("artifact_path"),
            sha256: try string("artifact_sha256"),
            sourceCommit: try string("source_commit"),
            bundleIdentifier: try string("bundle_id"),
            marketingVersion: try string("marketing_version"),
            build: try string("build"),
            planHash: try string("plan_hash")
        )
    }

    public var evidence: [String: JSONValue] {
        [
            "artifact_path": .string(path),
            "artifact_sha256": .string(sha256),
            "source_commit": .string(sourceCommit),
            "bundle_id": .string(bundleIdentifier),
            "marketing_version": .string(marketingVersion),
            "build": .string(build),
            "plan_hash": .string(planHash),
        ]
    }

    public func validate(against plan: ReleasePlan) throws {
        try SecretScanner.rejectSecrets(in: CanonicalJSON.data(for: self))
        var issues: [String] = []
        let expected = plan.artifact
        if path != expected.path { issues.append("artifact_path does not match plan") }
        if sourceCommit != expected.sourceCommit {
            issues.append("source_commit does not match plan")
        }
        if bundleIdentifier != expected.bundleIdentifier {
            issues.append("bundle_id does not match plan")
        }
        if marketingVersion != expected.marketingVersion {
            issues.append("marketing_version does not match plan")
        }
        if build != expected.build { issues.append("build does not match plan") }
        if planHash != plan.planHash { issues.append("plan_hash does not match plan") }
        let checksum = sha256.lowercased()
        if checksum.count != 64 || !checksum.allSatisfy({ $0.isHexDigit }) {
            issues.append("artifact_sha256 must be a 64-character hexadecimal SHA-256")
        }
        if sha256 != checksum {
            issues.append("artifact_sha256 must use canonical lowercase hexadecimal")
        }
        guard issues.isEmpty else { throw ReleasePlanValidationError(issues: issues) }
    }
}

public struct ReleasePlanValidationError: Error, Equatable, Sendable, LocalizedError {
    public let issues: [String]

    public init(issues: [String]) { self.issues = issues }

    public var errorDescription: String? {
        "Release plan validation failed: \(issues.joined(separator: "; "))"
    }
}

/// The input is structurally identifiable, but this binary cannot safely
/// interpret its schema. This is a tool/input compatibility problem rather
/// than evidence that immutable content was changed.
public struct UnsupportedReleasePlanSchemaError: Error, Equatable, Sendable, LocalizedError {
    public let schemaVersion: String
    public let currentSchemaVersion: String
    public let document: String
    public let recoverySuggestion: String

    public init(
        schemaVersion: String,
        currentSchemaVersion: String,
        document: String,
        recoverySuggestion: String
    ) {
        self.schemaVersion = schemaVersion
        self.currentSchemaVersion = currentSchemaVersion
        self.document = document
        self.recoverySuggestion = recoverySuggestion
    }

    public var errorDescription: String? {
        let accepted = document == "plan"
            ? ReleasePlan.executableSealedSchemaVersions.sorted().joined(separator: ", ")
            : currentSchemaVersion
        return "unsupported schemaVersion \(schemaVersion); this binary accepts \(document) schema \(accepted) (current \(currentSchemaVersion)). \(recoverySuggestion)"
    }
}
