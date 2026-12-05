import Foundation

/// Fixed guard families; never caller-selected policy names or scripts.
public enum ProtectedAPIAction: String, Codable, CaseIterable, Sendable {
    case addGroupTesters, addTesterGroups, addTesterBuilds, addBuildGroups, addBuildTesters
    case createDraftVersion, deleteDraftVersion, deleteEmptyUpload, removeDraftReviewItem, deleteUnstartedExperiment, bindAppClip, bindAppClipVersion

    public var operationID: String {
        switch self {
        case .addGroupTesters: "betaGroups_betaTesters_createToManyRelationship"
        case .addTesterGroups: "betaTesters_betaGroups_createToManyRelationship"
        case .addTesterBuilds: "betaTesters_builds_createToManyRelationship"
        case .addBuildGroups: "builds_betaGroups_createToManyRelationship"
        case .addBuildTesters: "builds_individualTesters_createToManyRelationship"
        case .createDraftVersion: "appStoreVersions_createInstance"
        case .deleteDraftVersion: "appStoreVersions_deleteInstance"
        case .deleteEmptyUpload: "buildUploads_deleteInstance"
        case .removeDraftReviewItem: "reviewSubmissionItems_deleteInstance"
        case .deleteUnstartedExperiment: "appStoreVersionExperimentsV2_deleteInstance"
        case .bindAppClip: "appStoreVersions_appClipDefaultExperience_updateToOneRelationship"
        case .bindAppClipVersion: "appClipDefaultExperiences_releaseWithAppStoreVersion_updateToOneRelationship"
        }
    }
    public init(operationID: String) throws {
        guard let value = Self.allCases.first(where: { $0.operationID == operationID }) else {
            throw Self.rejected("This operation has no fixed protected preparation rule.")
        }
        self = value
    }
    public var effectDescription: String {
        switch self {
        case .addGroupTesters, .addTesterGroups:
            "Enroll the exact testers in the selected audience groups, granting access to current and future eligible builds in those groups; internal enrollment requires current team-role and app-access proof. Apple may send tester invitations. No build upload or Beta Review submission."
        case .addTesterBuilds, .addBuildTesters:
            "Grant the exact individual testers access to these already eligible external TestFlight builds. Apple may send tester invitations. No group creation, build upload or Beta Review submission."
        case .addBuildGroups:
            "Grant the exact external groups access to these already eligible TestFlight builds. Internal manual assignment remains closed under the observed API restriction. No upload, Beta Review submission or public App Store release."
        case .createDraftVersion:
            "Create only the explicitly numbered App Store version draft. No source version change, build requirement or binding, metadata replacement, release schedule, review submission or public release."
        case .deleteDraftVersion:
            "Irreversibly remove only an empty PREPARE_FOR_SUBMISSION version, with no build, listing localizations, review detail, App Clip, phase, experiment or delivery package."
        case .deleteEmptyUpload:
            "Irreversibly remove only an AWAITING_UPLOAD reservation with no uploaded date, build, asset files or upload files. This does not delete a processed build."
        case .removeDraftReviewItem:
            "Remove the exact READY_FOR_REVIEW item from its never-submitted READY_FOR_REVIEW parent. This does not cancel an active review or delete the referenced content."
        case .deleteUnstartedExperiment:
            "Irreversibly remove only a PREPARE_FOR_SUBMISSION experiment with no start/end date and no treatments. Running, reviewed or populated experiments remain closed."
        case .bindAppClip, .bindAppClipVersion:
            "Attach the exact unassigned default App Clip experience to an editable version before build binding. Replacing or clearing an existing experience remains closed."
        }
    }
    public var relationshipType: String? {
        switch self {
        case .addGroupTesters, .addBuildTesters: "betaTesters"
        case .addTesterGroups, .addBuildGroups: "betaGroups"
        case .addTesterBuilds: "builds"
        case .bindAppClip: "appClipDefaultExperiences"
        case .bindAppClipVersion: "appStoreVersions"
        default: nil
        }
    }
    public func resourceIDs(input: APIOperationInput) throws -> [String] {
        if self == .createDraftVersion { _ = try AppStoreDraftTarget(input: input); return [] }
        guard input.operationID == operationID, input.query.isEmpty, input.accept == nil,
              Set(input.path.keys) == ["id"], case .string(let id)? = input.path["id"],
              PhasedReleasePolicyContext.validResourceID(id) else { throw Self.rejected("Protected input needs the exact operation and one safe resource ID, without extra query or accept values.") }
        guard let type = relationshipType else {
            guard input.body == nil else { throw Self.rejected("Protected deletion cannot contain a body.") }
            return []
        }
        guard case .object(let body)? = input.body, Set(body.keys) == ["data"] else { throw Self.rejected("Protected relationship input needs only data.") }
        let members: [JSONValue]
        if self == .bindAppClip || self == .bindAppClipVersion {
            guard case .object? = body["data"], let value = body["data"] else { throw Self.rejected("App Clip clearing is not enabled; select an exact unassigned experience.") }
            members = [value]
        } else {
            guard case .array(let values)? = body["data"], !values.isEmpty, values.count <= 100 else { throw Self.rejected("Select 1–100 exact relationship members.") }
            members = values
        }
        let ids = try members.map { member -> String in
            guard case .object(let object) = member, Set(object.keys) == ["id", "type"],
                  object["type"] == .string(type), case .string(let id)? = object["id"],
                  PhasedReleasePolicyContext.validResourceID(id) else { throw Self.rejected("Protected relationship members need exact IDs/types with no inline authoring.") }
            return id
        }
        guard ids == ids.sorted(), Set(ids).count == ids.count else { throw Self.rejected("Protected members must be unique and sorted by resource ID.") }
        return ids
    }
    public static func rejected(_ message: String) -> OpsError {
        .init(code: .interactionRequired, message: message, details: ["remoteWrites": false])
    }
}

/// Only hashes of fresh read witnesses are persisted, never tester PII or signed URLs.
/// Witness keys identify every affected resource/collection in the consent preview.
public struct ProtectedAPIPolicyContext: Codable, Equatable, Sendable {
    public let schemaVersion: String
    public let projectID: String
    public let policySHA256: String
    public let appID: String
    public let bundleID: String
    public let action: ProtectedAPIAction
    public let input: APIOperationInput
    public let parentID: String?
    public let witnesses: [String: String]
    public let observedAt: String
    public init(projectID: String, policySHA256: String, appID: String, bundleID: String,
        action: ProtectedAPIAction, input: APIOperationInput, parentID: String?, witnesses: [String: String], at: Date) {
        schemaVersion = PellarSchemaVersion.v1; self.projectID = projectID; self.policySHA256 = policySHA256
        self.appID = appID; self.bundleID = bundleID; self.action = action; self.input = input
        self.parentID = parentID; self.witnesses = witnesses; observedAt = ISO8601DateFormatter().string(from: at)
    }
    public func validate(input: APIOperationInput) throws {
        guard schemaVersion == PellarSchemaVersion.v1, input == self.input,
              AssetLibraryPlan.validID(projectID), AssetLibraryPlan.validSHA(policySHA256),
              PhasedReleasePolicyContext.validResourceID(appID), bundleID.contains("."),
              AssetLibraryPlan.validID(bundleID), !witnesses.isEmpty, witnesses.count <= 1000,
              witnesses.allSatisfy({ !$0.key.isEmpty && $0.key.utf8.count <= 512 && AssetLibraryPlan.validSHA($0.value) }),
              ISO8601DateFormatter().date(from: observedAt) != nil,
              (action == .removeDraftReviewItem ? parentID.map(PhasedReleasePolicyContext.validResourceID) == true : parentID == nil)
        else { throw ProtectedAPIAction.rejected("Invalid protected operation context or parent proof.") }
        _ = try action.resourceIDs(input: input)
    }
    public var factsSHA256: String {
        get throws {
            var facts = try CanonicalJSON.object(from: self); facts.removeValue(forKey: "observedAt")
            return try CanonicalJSON.sha256(of: facts)
        }
    }
}
