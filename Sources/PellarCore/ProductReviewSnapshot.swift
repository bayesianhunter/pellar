import Foundation

public enum ProductReviewKind: String, Codable, CaseIterable, Sendable {
    case inAppPurchase, subscription, subscriptionGroup
    public var parentType: String {
        switch self { case .inAppPurchase: "inAppPurchases"; case .subscription: "subscriptions"; case .subscriptionGroup: "subscriptionGroups" }
    }
    public var versionType: String {
        switch self { case .inAppPurchase: "inAppPurchaseVersions"; case .subscription: "subscriptionVersions"; case .subscriptionGroup: "subscriptionGroupVersions" }
    }
    public var relationship: String { rawValue + "Version" }
    public var parentPath: String { (self == .inAppPurchase ? "/v2/" : "/v1/") + parentType }
    public var screenshotType: String { self == .inAppPurchase ? "inAppPurchaseAppStoreReviewScreenshots" : "subscriptionAppStoreReviewScreenshots" }
}

public struct ProductReviewTarget: Codable, Equatable, Sendable {
    public let kind: ProductReviewKind
    public let parentID: String
    public let versionID: String
    public let productType: String
    public let groupID: String?
    public var key: String { kind.rawValue + ":" + versionID }
    public init(kind: ProductReviewKind, parentID: String, versionID: String, productType: String, groupID: String? = nil) {
        self.kind = kind; self.parentID = parentID; self.versionID = versionID; self.productType = productType; self.groupID = groupID
    }
}

public struct ProductReviewAppVersion: Codable, Equatable, Sendable {
    public let versionID: String
    public let buildID: String
    public var key: String { "appStoreVersion:" + versionID }
    public init(versionID: String, buildID: String) {
        self.versionID = versionID
        self.buildID = buildID
    }
}

public struct ProductReviewSnapshot: Codable, Equatable, Sendable {
    public let appID: String
    public let bundleID: String
    public let platform: String
    public let identity: APICredentialIdentity
    public let projectID: String?
    public let projectPolicySHA256: String?
    public let targets: [ProductReviewTarget]
    public let appVersion: ProductReviewAppVersion?
    public let facts: [String: JSONValue]
    public let recoverySubmissionID: String?
    public let recoveryItems: [String: String]
    public let originalRunID: String?
    public init(appID: String, bundleID: String, platform: String, identity: APICredentialIdentity,
                projectID: String? = nil, projectPolicySHA256: String? = nil, targets: [ProductReviewTarget], facts: [String: JSONValue], recoverySubmissionID: String? = nil,
                recoveryItems: [String: String] = [:], originalRunID: String? = nil, appVersion: ProductReviewAppVersion? = nil) {
        self.appID = appID; self.bundleID = bundleID; self.platform = platform; self.identity = identity
        self.projectID = projectID; self.projectPolicySHA256 = projectPolicySHA256
        self.targets = targets; self.facts = facts; self.recoverySubmissionID = recoverySubmissionID
        self.recoveryItems = recoveryItems; self.originalRunID = originalRunID
        self.appVersion = appVersion
    }
    public var itemKeys: [String] {
        (appVersion.map { [$0.key] } ?? []) + targets.map(\.key)
    }
    public var reviewScope: String {
        guard let appVersion, case .object(let app)? = facts["appStoreVersion"],
              case .string(let version)? = app["versionString"], case .string(let build)? = app["buildNumber"],
              case .string(let release)? = app["releaseType"] else {
            return "Product versions only. No app binary submission, price change or sale authorization."
        }
        let releaseEffect: String
        if release == "MANUAL" { releaseEffect = "A separate manual release will be required after approval." }
        else if release == "SCHEDULED", case .string(let date)? = app["earliestReleaseDate"] {
            releaseEffect = "Apple may release to customers automatically after approval from \(date)."
        } else { releaseEffect = "Apple may release to customers automatically after approval." }
        let rollout: String
        if app["phasedRelease"] == .null {
            rollout = "No phased release is configured. Automatic updates will not be staggered."
        } else if case .object(let phase)? = app["phasedRelease"], case .string(let id)? = phase["id"], phase["state"] == "INACTIVE" {
            rollout = "Phased release \(id) is INACTIVE. Automatic updates will roll out in stages after release."
        } else {
            rollout = "Phased release and ordered media are unverified. Prepare a new joint review before any write."
        }
        return "Submit the app version \(version) (\(appVersion.versionID)) with build \(build) (\(appVersion.buildID)) and every selected product in one submission. \(releaseEffect) \(rollout) No price or release policy changes. App information, copyright and App Review details are not sealed. Check them before authorizing."
    }
    public func validate() throws {
        _ = try identity.validated()
        guard (projectID == nil) == (projectPolicySHA256 == nil), projectID.map(AssetLibraryPlan.validID) ?? true,
              projectPolicySHA256.map(AssetLibraryPlan.validSHA) ?? true else { throw Self.blocked("Project policy binding is incomplete.") }
        let factKeys: Set<String> = appVersion == nil ? ["app", "approvedApp", "approvedTypes", "targets"] : ["app", "appStoreVersion", "approvedTypes", "targets"]
        guard AssetLibraryPlan.validID(appID), !bundleID.isEmpty, ["IOS", "MAC_OS", "TV_OS", "VISION_OS"].contains(platform),
              !targets.isEmpty, itemKeys.count <= 200, Set(targets.map(\.key)).count == targets.count,
              Set(targets.map { $0.kind.rawValue + ":" + $0.parentID }).count == targets.count,
              Set(facts.keys) == factKeys,
              case .object(let rows)? = facts["targets"], Set(rows.keys) == Set(targets.map(\.key)),
              case .object(let approved)? = facts["approvedTypes"],
              targets.allSatisfy({ AssetLibraryPlan.validID($0.parentID) && AssetLibraryPlan.validID($0.versionID)
                  && !$0.productType.isEmpty && ($0.groupID.map(AssetLibraryPlan.validID) ?? true)
                  && (appVersion != nil || $0.kind == .subscriptionGroup || approved[$0.productType] != nil) }) else {
            throw Self.blocked("Product review needs exact targets, complete facts and either an app version or same-type approval evidence.")
        }
        if let appVersion {
            guard AssetLibraryPlan.validID(appVersion.versionID), AssetLibraryPlan.validID(appVersion.buildID),
                  case .object(let app)? = facts["appStoreVersion"], app["id"] == .string(appVersion.versionID),
                  app["buildID"] == .string(appVersion.buildID), app["appID"] == .string(appID), app["platform"] == .string(platform),
                  case .string(let version)? = app["versionString"], !version.isEmpty,
                  case .string(let build)? = app["buildNumber"], !build.isEmpty,
                  case .string(let release)? = app["releaseType"], ["MANUAL", "AFTER_APPROVAL", "SCHEDULED"].contains(release)
            else { throw Self.blocked("Joint submission requires one exact app version, build and release policy.") }
            if release == "SCHEDULED" {
                guard case .string(let date)? = app["earliestReleaseDate"], !date.isEmpty else {
                    throw Self.blocked("Scheduled release date is missing.")
                }
            }
            if let phase = app["phasedRelease"] {
                guard case .string(let hash)? = app["listingSHA256"], AssetLibraryPlan.validSHA(hash) else {
                    throw Self.blocked("Joint review needs the exact ordered storefront media and copy digest.")
                }
                if phase != .null {
                    guard case .object(let fields) = phase, fields["state"] == "INACTIVE", case .string(let id)? = fields["id"],
                          PhasedReleasePolicyContext.validResourceID(id) else {
                        throw Self.blocked("The sealed phased release identity or state is invalid.")
                    }
                }
            }
        }
        if let submission = recoverySubmissionID {
            guard AssetLibraryPlan.validID(submission), originalRunID.flatMap(UUID.init(uuidString:)) != nil,
                  Set(recoveryItems.keys) == Set(itemKeys), Set(recoveryItems.values).count == recoveryItems.count,
                  recoveryItems.values.allSatisfy(AssetLibraryPlan.validID) else { throw Self.blocked("Recovery requires the original run and every exact draft item.") }
        } else if !recoveryItems.isEmpty || originalRunID != nil { throw Self.blocked("Recovery IDs cannot be partial.") }
    }
    public static func blocked(_ message: String) -> OpsError { .init(code: .interactionRequired, message: message) }
}

public struct ProductReviewOperation: Codable, Equatable, Sendable {
    public enum Phase: String, Codable, Sendable { case createSubmission, addItem, submit }
    public let snapshot: ProductReviewSnapshot
    public let phase: Phase
    public let targetKey: String?
    public init(snapshot: ProductReviewSnapshot, phase: Phase, targetKey: String? = nil) {
        self.snapshot = snapshot; self.phase = phase; self.targetKey = targetKey
    }
    public static func operations(_ snapshot: ProductReviewSnapshot) -> [ProductPagePlan.Operation] {
        if snapshot.recoverySubmissionID != nil {
            return [.init(id: "review-submit", action: .submitProductVersions, productReview: .init(snapshot: snapshot, phase: .submit))]
        }
        return [.init(id: "review-create", action: .submitProductVersions, productReview: .init(snapshot: snapshot, phase: .createSubmission))]
            + snapshot.itemKeys.enumerated().map { index, key in
                .init(id: "review-item-\(index)", action: .submitProductVersions, productReview: .init(snapshot: snapshot, phase: .addItem, targetKey: key))
            }
            + [.init(id: "review-submit", action: .submitProductVersions, productReview: .init(snapshot: snapshot, phase: .submit))]
    }
    public static func validate(_ draft: ProductPagePlan.Draft) throws {
        guard let snapshot = draft.operations.first?.productReview?.snapshot else { return }
        try snapshot.validate()
        guard snapshot.appID == draft.appID, draft.operations == operations(snapshot) else {
            throw ProductReviewSnapshot.blocked("Product review must contain exactly its ordered submission, item and submit effects; unrelated effects are refused.")
        }
    }
}

public struct ProductReviewScreenshot: Codable, Equatable, Sendable {
    public let appID: String
    public let bundleID: String
    public let identity: APICredentialIdentity
    public let kind: ProductReviewKind
    public let parentID: String
    public let path: String
    public let fileName: String
    public let fileSize: Int64
    public let sha256: String
    public let md5: String
    public init(appID: String, bundleID: String, identity: APICredentialIdentity, kind: ProductReviewKind, parentID: String,
                path: String, fileName: String, fileSize: Int64, sha256: String, md5: String) {
        self.appID = appID; self.bundleID = bundleID; self.identity = identity; self.kind = kind; self.parentID = parentID
        self.path = path; self.fileName = fileName; self.fileSize = fileSize; self.sha256 = sha256; self.md5 = md5
    }
    public func validate() throws {
        _ = try identity.validated()
        guard kind != .subscriptionGroup, AssetLibraryPlan.validID(appID), AssetLibraryPlan.validID(parentID),
              !bundleID.isEmpty, path.hasPrefix("/"), URL(fileURLWithPath: path).standardized.path == path,
              URL(fileURLWithPath: path).lastPathComponent == fileName, !fileName.isEmpty,
              fileSize > 0, fileSize <= 50 * 1_024 * 1_024, AssetLibraryPlan.validSHA(sha256),
              md5.count == 32, md5.allSatisfy({ $0.isHexDigit && !$0.isUppercase }) else {
            throw ProductReviewSnapshot.blocked("Review screenshot needs an exact parent and bounded hashed regular image file.")
        }
    }
}
