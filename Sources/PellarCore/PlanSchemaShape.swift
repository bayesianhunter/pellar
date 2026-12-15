import CryptoKit
import CoreFoundation
import Foundation
enum PlanSchemaShape {
    enum Document { case draft, plan }

    /// Does not enforce the version; callers that skip that check must say why.
    static func schemaVersion(in data: Data, document: Document) throws -> String {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ReleasePlanValidationError(issues: ["release plan document must be a JSON object"])
        }
        guard let schemaVersion = root["schemaVersion"] as? String, !schemaVersion.isEmpty else {
            throw ReleasePlanValidationError(issues: ["schemaVersion must be an explicit string"])
        }
        return schemaVersion
    }

    static func requireExecutableSchema(in data: Data) throws {
        let observed = try schemaVersion(in: data, document: .plan)
        guard ReleasePlan.executableSealedSchemaVersions.contains(observed) else {
            throw UnsupportedReleasePlanSchemaError(
                schemaVersion: observed,
                currentSchemaVersion: ReleasePlan.currentSchemaVersion,
                document: "plan",
                recoverySuggestion: "Use the tool version that created this sealed plan; do not edit or regenerate it."
            )
        }
    }

    static func requireCurrentSchema(in data: Data, document: Document) throws {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ReleasePlanValidationError(issues: ["release plan document must be a JSON object"])
        }
        guard let schemaVersion = root["schemaVersion"] as? String else {
            throw ReleasePlanValidationError(issues: ["schemaVersion must be an explicit string"])
        }
        guard schemaVersion == ReleasePlan.currentSchemaVersion else {
            let recoverySuggestion: String
            switch document {
            case .draft:
                recoverySuggestion = "Author a new draft using the current schema; do not relabel an older draft."
            case .plan:
                recoverySuggestion = "Use the tool version that created this sealed plan; do not edit or regenerate it."
            }
            let documentName: String
            switch document {
            case .draft: documentName = "draft"
            case .plan: documentName = "plan"
            }
            throw UnsupportedReleasePlanSchemaError(
                schemaVersion: schemaVersion,
                currentSchemaVersion: ReleasePlan.currentSchemaVersion,
                document: documentName,
                recoverySuggestion: recoverySuggestion
            )
        }
    }

    static func rejectUnknownKeys(in data: Data, document: Document) throws {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ReleasePlanValidationError(issues: ["release plan document must be a JSON object"])
        }
        var issues: [String] = []
        let common: Set<String> = [
            "schemaVersion", "createdAt", "app", "release", "build", "archive", "export",
            "source", "artifact", "testFlight", "appStore", "crashSymbols",
        ]
        // `predecessor` is derived at plan creation, never accepted from a draft.
        check(
            root,
            allowed: document == .plan
                ? common.union(["planHash", "steps", "predecessor", "remoteBuild"]) : common,
            path: "$",
            issues: &issues)
        checkObject(root["remoteBuild"], allowed: ["buildID", "appID", "bundleIdentifier", "marketingVersion", "build", "platform", "uploadedDate", "buildUploadID"], path: "$.remoteBuild", issues: &issues)
        checkObject(root["app"], allowed: ["id", "bundleIdentifier"], path: "$.app", issues: &issues)
        checkObject(root["release"], allowed: ["marketingVersion", "build"], path: "$.release", issues: &issues)
        checkObject(root["build"], allowed: ["scheme", "configuration"], path: "$.build", issues: &issues)
        checkObject(root["archive"], allowed: ["path"], path: "$.archive", issues: &issues)
        checkObject(root["export"], allowed: ["optionsPath", "generatedOptionsSHA256"], path: "$.export", issues: &issues)
        checkObject(
            root["crashSymbols"],
            allowed: ["provider", "organization", "project", "regionURL"],
            path: "$.crashSymbols",
            issues: &issues,
            optional: true
        )
        checkObject(root["source"], allowed: ["repository", "commit", "dirty", "dirtyPolicy"], path: "$.source", issues: &issues)
        if let source = root["source"] as? [String: Any] {
            checkObject(source["repository"], allowed: ["host", "path", "endpoint"], path: "$.source.repository", issues: &issues)
            if let repository = source["repository"] as? [String: Any] {
                checkObject(repository["endpoint"], allowed: ["transport", "port"], path: "$.source.repository.endpoint", issues: &issues)
            }
        }
        checkObject(
            root["artifact"],
            allowed: ["path", "sourceCommit", "bundleIdentifier", "marketingVersion", "build"],
            path: "$.artifact",
            issues: &issues
        )
        checkObject(
            root["testFlight"],
            allowed: [
                "groups", "betaReviewIntent", "reviewNotes", "reviewContact", "whatToTest",
                "reviewAccess",
            ],
            path: "$.testFlight",
            issues: &issues
        )
        if let testFlight = root["testFlight"] as? [String: Any] {
            if let groups = testFlight["groups"] as? [Any] {
                for (index, value) in groups.enumerated() {
                    checkObject(
                        value,
                        allowed: ["id", "audience", "distribution"],
                        path: "$.testFlight.groups[\(index)]",
                        issues: &issues
                    )
                }
            }
            checkObject(
                testFlight["reviewContact"],
                allowed: ["firstName", "lastName", "email", "phone"],
                path: "$.testFlight.reviewContact",
                issues: &issues,
                optional: true
            )
            if let whatToTest = testFlight["whatToTest"] as? [Any] {
                for (index, value) in whatToTest.enumerated() {
                    checkObject(
                        value,
                        allowed: ["locale", "text"],
                        path: "$.testFlight.whatToTest[\(index)]",
                        issues: &issues
                    )
                }
            }
            checkObject(
                testFlight["reviewAccess"],
                allowed: ["demoAccountRequired", "demoAccountName", "runtimeLogin"],
                path: "$.testFlight.reviewAccess",
                issues: &issues,
                optional: true
            )
            if let access = testFlight["reviewAccess"] as? [String: Any] {
                checkObject(
                    access["runtimeLogin"],
                    allowed: ["scheme", "identifier"],
                    path: "$.testFlight.reviewAccess.runtimeLogin",
                    issues: &issues,
                    optional: true
                )
            }
        }
        checkObject(
            root["appStore"],
            allowed: [
                "submission", "platform", "releasePolicy", "phasedRelease", "readiness",
                "localizations", "listing", "screenshots", "metadataAuthoring", "reviewDetail",
                "usesNonExemptEncryption", "copyForward",
            ],
            path: "$.appStore", issues: &issues
        )
        if let appStore = root["appStore"] as? [String: Any] {
            if let copyForward = appStore["copyForward"] as? [String: Any] {
                check(
                    copyForward,
                    allowed: ["sourceVersion", "sourceVersionID", "screenshotSets", "previewSets"],
                    path: "$.appStore.copyForward", issues: &issues
                )
                for field in ["screenshotSets", "previewSets"] {
                    for (index, set) in (copyForward[field] as? [Any] ?? []).enumerated() {
                        checkObject(
                            set, allowed: ["locale", "displayType", "assets"],
                            path: "$.appStore.copyForward.\(field)[\(index)]", issues: &issues
                        )
                        let assets = (set as? [String: Any])?["assets"] as? [Any] ?? []
                        for (assetIndex, asset) in assets.enumerated() {
                            checkObject(
                                asset, allowed: ["id", "fileName"],
                                path: "$.appStore.copyForward.\(field)[\(index)].assets[\(assetIndex)]",
                                issues: &issues
                            )
                        }
                    }
                }
            }
            // Codable drops a misspelled key, so the plan would seal and hash copy the user never saw.
            if let localizations = appStore["localizations"] as? [Any] {
                for (index, value) in localizations.enumerated() {
                    checkObject(
                        value,
                        allowed: [
                            "locale", "whatsNew", "description", "keywords",
                            "promotionalText", "supportURL", "marketingURL",
                        ],
                        path: "$.appStore.localizations[\(index)]",
                        issues: &issues
                    )
                }
            }
            // A misspelled optional `subtitle` would decode as nil and the sync would clear it.
            if let listing = appStore["listing"] as? [Any] {
                for (index, value) in listing.enumerated() {
                    checkObject(
                        value,
                        allowed: ["locale", "name", "subtitle"],
                        path: "$.appStore.listing[\(index)]",
                        issues: &issues
                    )
                }
            }
            // Draft-only: sealed plans of older schemas must keep their decode and hash semantics.
            if document == .draft, let screenshots = appStore["screenshots"] as? [Any] {
                for (index, value) in screenshots.enumerated() {
                    checkObject(
                        value,
                        allowed: ["locale", "displayType", "files"],
                        path: "$.appStore.screenshots[\(index)]",
                        issues: &issues
                    )
                    guard let screenshot = value as? [String: Any],
                          let files = screenshot["files"] as? [Any]
                    else { continue }
                    for (fileIndex, file) in files.enumerated() {
                        checkObject(
                            file,
                            allowed: ["fileName", "path", "sha256"],
                            path: "$.appStore.screenshots[\(index)].files[\(fileIndex)]",
                            issues: &issues
                        )
                    }
                }
            }
            if let reviewDetail = appStore["reviewDetail"] as? [String: Any] {
                checkObject(
                    reviewDetail,
                    allowed: ["contact", "notes", "access"],
                    path: "$.appStore.reviewDetail", issues: &issues
                )
                checkObject(
                    reviewDetail["contact"],
                    allowed: ["firstName", "lastName", "email", "phone"],
                    path: "$.appStore.reviewDetail.contact", issues: &issues
                )
                checkObject(
                    reviewDetail["access"],
                    allowed: ["demoAccountRequired", "demoAccountName", "runtimeLogin"],
                    path: "$.appStore.reviewDetail.access", issues: &issues
                )
                if let access = reviewDetail["access"] as? [String: Any] {
                    checkObject(
                        access["runtimeLogin"],
                        allowed: ["scheme", "identifier"],
                        path: "$.appStore.reviewDetail.access.runtimeLogin",
                        issues: &issues,
                        optional: true
                    )
                }
            }
            checkObject(
                appStore["readiness"],
                allowed: [
                    "requiredLocales", "screenshotsRequired", "appPreviewsRequired",
                    "reviewDetailRequired", "manualGates",
                ],
                path: "$.appStore.readiness", issues: &issues
            )
        }
        if document == .plan {
            checkObject(
                root["predecessor"],
                allowed: [
                    "planHash", "runID", "stepID", "evidenceSHA256", "buildUploadID",
                    "buildID", "artifactSHA256", "testFlightTerminal",
                ],
                path: "$.predecessor",
                issues: &issues,
                optional: true
            )
            if let predecessor = root["predecessor"] as? [String: Any] {
                checkObject(
                    predecessor["testFlightTerminal"],
                    allowed: ["stepID", "buildUploadID", "buildID", "evidenceSHA256"],
                    path: "$.predecessor.testFlightTerminal",
                    issues: &issues,
                    optional: true
                )
            }
            if let steps = root["steps"] as? [Any] {
                for (index, value) in steps.enumerated() {
                    checkObject(
                        value,
                        allowed: [
                            "id", "kind", "irreversible", "requiredEvidence",
                            "advisoryPreconditions", "advisoryPostcondition",
                        ],
                        path: "$.steps[\(index)]",
                        issues: &issues
                    )
                }
            }
        }
        guard issues.isEmpty else { throw ReleasePlanValidationError(issues: issues) }
    }

    private static func checkObject(
        _ value: Any?,
        allowed: Set<String>,
        path: String,
        issues: inout [String],
        optional: Bool = false
    ) {
        if optional, value == nil || value is NSNull { return }
        guard let object = value as? [String: Any] else { return }
        check(object, allowed: allowed, path: path, issues: &issues)
    }

    private static func check(
        _ object: [String: Any],
        allowed: Set<String>,
        path: String,
        issues: inout [String]
    ) {
        for key in object.keys where !allowed.contains(key) {
            issues.append("unknown key at \(path).\(key)")
        }
    }
}
