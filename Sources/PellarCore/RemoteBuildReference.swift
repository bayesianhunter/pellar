import Foundation

/// Identity selected from ASC. It carries no claim about a local archive,
/// source commit, IPA digest, symbol upload or historical TestFlight run.
public struct RemoteBuildReference: Codable, Equatable, Sendable {
    public let buildID: String
    public let appID: String
    public let bundleIdentifier: String
    public let marketingVersion: String
    public let build: String
    public let platform: String
    public let uploadedDate: String
    public let buildUploadID: String?

    public init(buildID: String, appID: String, bundleIdentifier: String, marketingVersion: String,
                build: String, platform: String, uploadedDate: String, buildUploadID: String? = nil) {
        self.buildID = buildID; self.appID = appID; self.bundleIdentifier = bundleIdentifier
        self.marketingVersion = marketingVersion; self.build = build; self.platform = platform
        self.uploadedDate = uploadedDate; self.buildUploadID = buildUploadID
    }

    public var evidence: [String: JSONValue] {
        var fields: [String: JSONValue] = [
            ReleaseEvidenceKey.remoteBuildID: .string(buildID), "app_id": .string(appID), "bundle_id": .string(bundleIdentifier),
            "marketing_version": .string(marketingVersion), "build": .string(build), "platform": .string(platform),
            "uploaded_date": .string(uploadedDate), "build_origin": .string("asc_existing_build"),
            "source_provenance": .string("not_observed"), "artifact_provenance": .string("not_observed"),
            "testflight_provenance": .string("not_claimed"),
        ]
        if let buildUploadID { fields[ReleaseEvidenceKey.buildUploadID] = .string(buildUploadID) }
        return fields
    }

    public func issues(app: ReleasePlan.AppIdentity, release: ReleasePlan.ReleaseIdentity, platform expectedPlatform: String) -> [String] {
        var issues: [String] = []
        if buildID.isEmpty || buildID.contains("/") || appID.isEmpty { issues.append("remote build IDs must be explicit canonical identifiers") }
        if appID != app.id || bundleIdentifier != app.bundleIdentifier || marketingVersion != release.marketingVersion
            || build != release.build || platform != expectedPlatform { issues.append("remote build identity differs from the plan") }
        let date = ISO8601DateFormatter()
        if date.date(from: uploadedDate) == nil {
            date.formatOptions.insert(.withFractionalSeconds)
            if date.date(from: uploadedDate) == nil { issues.append("remote build uploadedDate must be an explicit ASC timestamp") }
        }
        if buildUploadID != nil { issues.append("remote selection does not observe an upload record; its upload ID must remain absent") }
        return issues
    }
}
