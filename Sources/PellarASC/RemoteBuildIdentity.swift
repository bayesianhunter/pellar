import Foundation
import PellarCore

public struct ASCPreReleaseVersionResource: Decodable, Sendable {
    public struct Attributes: Decodable, Sendable { public let version: String?; public let platform: String? }
    public let id: String
    public let attributes: Attributes?
}

public protocol RemoteBuildIdentityClient: Sendable {
    func getBuild(id: String) async throws -> ASCBuildResource
    func getBuildApp(id: String) async throws -> ASCAppResource
    func getBuildPreReleaseVersion(id: String) async throws -> ASCPreReleaseVersionResource
}

extension ASCClient: RemoteBuildIdentityClient {}

public enum RemoteBuildIdentity {
    public static func observe(id: String, appID: String, bundleIdentifier: String, marketingVersion: String,
                               platform: String, client: any RemoteBuildIdentityClient) async throws -> RemoteBuildReference {
        guard !id.isEmpty, id.range(of: #"^[A-Za-z0-9-]+$"#, options: .regularExpression) != nil else { throw invalid("Choose one exact ASC build ID.") }
        let build = try await client.getBuild(id: id)
        let app = try await client.getBuildApp(id: id)
        let train = try await client.getBuildPreReleaseVersion(id: id)
        guard build.id == id, app.id == appID, app.attributes?.bundleId == bundleIdentifier,
              train.attributes?.version == marketingVersion, train.attributes?.platform == platform,
              build.attributes?.processingState == "VALID", build.attributes?.expired == false,
              build.attributes?.buildAudienceType == "APP_STORE_ELIGIBLE",
              let number = build.attributes?.version, !number.isEmpty,
              let uploaded = build.attributes?.uploadedDate else { throw invalid("Selected build does not prove the exact app, version, platform, VALID state and App Store eligibility.") }
        let selected = RemoteBuildReference(buildID: id, appID: appID, bundleIdentifier: bundleIdentifier,
                                          marketingVersion: marketingVersion, build: number, platform: platform, uploadedDate: uploaded)
        guard selected.issues(app: .init(id: appID, bundleIdentifier: bundleIdentifier), release: .init(marketingVersion: marketingVersion, build: number), platform: platform).isEmpty else { throw invalid("Selected build has incomplete ASC identity.") }
        return selected
    }
    private static func invalid(_ message: String) -> OpsError { .init(code: .remoteStateError, message: message) }
}
