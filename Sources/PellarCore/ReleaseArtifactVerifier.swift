import Foundation
public protocol ReleaseArtifactVerifying: Sendable {
    func verifyArtifact(
        _ fingerprint: ReleaseArtifactFingerprint,
        against plan: ReleasePlan
    ) throws
}

public struct LocalReleaseArtifactVerifier: ReleaseArtifactVerifying {
    public init() {}

    public func verifyArtifact(
        _ fingerprint: ReleaseArtifactFingerprint,
        against plan: ReleasePlan
    ) throws {
        try fingerprint.validate(against: plan)
        let url = URL(fileURLWithPath: fingerprint.path)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw ReleasePlanValidationError(issues: [
                "journal-bound artifact is missing at \(url.path)"
            ])
        }
        let actual = try ArtifactHashing.sha256(of: url)
        guard actual == fingerprint.sha256 else {
            throw ReleasePlanValidationError(issues: [
                "journal-bound artifact SHA-256 changed: expected \(fingerprint.sha256), observed \(actual)"
            ])
        }
    }
}
