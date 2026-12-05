import CryptoKit
import CoreFoundation
import Foundation
public enum ReleasePlanFile {
    public static func decodeDraft(_ data: Data) throws -> ReleasePlanDraft {
        try SecretScanner.rejectSecrets(in: data)
        try PlanSchemaShape.requireCurrentSchema(in: data, document: .draft)
        try PlanSchemaShape.rejectUnknownKeys(in: data, document: .draft)
        let draft = try JSONDecoder().decode(ReleasePlanDraft.self, from: data)
        try ReleasePlanFactory.validateDraftInputShape(draft)
        return draft
    }

    /// Accepts the current schema and every sealed schema in
    /// `ReleasePlan.executableSealedSchemaVersions`; anything else fails
    /// closed before shape validation.
    public static func decodePlan(_ data: Data) throws -> ReleasePlan {
        try SecretScanner.rejectSecrets(in: data)
        try PlanSchemaShape.requireExecutableSchema(in: data)
        try PlanSchemaShape.rejectUnknownKeys(in: data, document: .plan)
        let plan = try JSONDecoder().decode(ReleasePlan.self, from: data)
        try ReleasePlanFactory.validate(plan)
        return plan
    }

    /// Reads a sealed Pellar predecessor for promotion. Any other schema is
    /// rejected; this tool never relabels, migrates or replays it.
    public static func decodeSealedPredecessorPlan(
        _ data: Data
    ) throws -> (plan: ReleasePlan, schemaVersion: String) {
        try SecretScanner.rejectSecrets(in: data)
        let observed = try PlanSchemaShape.schemaVersion(in: data, document: .plan)
        guard ReleasePlan.supportedSealedPredecessorSchemaVersions.contains(observed) else {
            throw UnsupportedReleasePlanSchemaError(
                schemaVersion: observed,
                currentSchemaVersion: ReleasePlan.currentSchemaVersion,
                document: "sealed predecessor plan",
                recoverySuggestion: "Keep historical artifacts read-only; do not relabel or replay them with Pellar."
            )
        }
        try PlanSchemaShape.rejectUnknownKeys(in: data, document: .plan)
        let plan = try JSONDecoder().decode(ReleasePlan.self, from: data)
        try ReleasePlanFactory.validate(plan)
        return (plan, observed)
    }

    public static func readDraft(at url: URL) throws -> ReleasePlanDraft {
        try decodeDraft(read(url, subject: "release plan draft"))
    }

    public static func readPlan(at url: URL) throws -> ReleasePlan {
        try decodePlan(read(url, subject: "release plan"))
    }

    public static func readSealedPredecessorPlan(
        at url: URL
    ) throws -> (plan: ReleasePlan, schemaVersion: String) {
        try decodeSealedPredecessorPlan(read(url, subject: "sealed predecessor plan"))
    }

    /// A missing file stays Foundation's no-such-file error, which commands report as a configuration error.
    private static func read(_ url: URL, subject: String) throws -> Data {
        let data: Data?
        do {
            data = try SecureLocalFile.readBoundedRegularFileIfPresent(
                at: url.path, maximumBytes: maximumPlanBytes, subject: subject
            )
        } catch let error as SecureLocalFile.Error {
            throw ReleasePlanValidationError(issues: [error.message])
        }
        guard let data else { throw CocoaError(.fileReadNoSuchFile, userInfo: [NSFilePathErrorKey: url.path]) }
        return data
    }

    /// Atomic, immutable persistence: creating the same plan again is a no-op;
    /// trying to replace an existing path with different bytes fails closed.
    public static func write(_ plan: ReleasePlan, to url: URL) throws {
        // Also rechecks secrets and the canonical hash before touching disk.
        try ReleasePlanFactory.validate(plan)
        let bytes = try CanonicalJSON.data(for: plan)
        // Created 0600, never narrowed afterwards: a plan carries the review
        // contact's personal details. The no-replace publish is one atomic
        // syscall; `false` means something is already there.
        let published: Bool
        do {
            published = try SecureLocalFile.publishPrivate(
                bytes, at: url.path, replacingExisting: false
            )
        } catch let error as SecureLocalFile.Error {
            throw ReleasePlanValidationError(issues: [error.message])
        }
        if published { return }
        // Adopt before comparing: comparing bytes alone would follow a symlink to an
        // attacker's file and leave a 0644 plan world-readable.
        let existing: Data
        do {
            try SecureLocalFile.adoptExistingPrivateFile(at: url.path, subject: "release plan")
            existing = try SecureLocalFile.readBoundedRegularFile(
                at: url.path,
                maximumBytes: Self.maximumPlanBytes,
                requiresPrivateOwnership: true,
                subject: "release plan"
            )
        } catch let error as SecureLocalFile.Error {
            throw ReleasePlanValidationError(issues: [error.message])
        }
        guard existing == bytes else {
            throw ReleasePlanValidationError(issues: [
                "refusing to overwrite a different immutable plan at \(url.path)"
            ])
        }
    }

    /// Plans and drafts are a few kilobytes; every read of one is bounded like every tool-owned read.
    static let maximumPlanBytes = 4 * 1_024 * 1_024
}
