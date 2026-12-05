import Foundation

public struct AppStoreDraftTarget: Equatable, Sendable {
    public let appID: String
    public let marketingVersion: String
    public let platform: String

    public init(appID: String, marketingVersion: String, platform: String) throws {
        guard PhasedReleasePolicyContext.validResourceID(appID),
              marketingVersion.utf8.count <= 30,
              marketingVersion.range(of: #"^[0-9]+(\.[0-9]+){0,2}$"#, options: .regularExpression) == marketingVersion.startIndex..<marketingVersion.endIndex,
              ["IOS", "MAC_OS", "TV_OS", "VISION_OS"].contains(platform) else {
            throw ProtectedAPIAction.rejected("Use an exact app ID, a numeric marketing version with one to three components, and a supported platform.")
        }
        self.appID = appID; self.marketingVersion = marketingVersion; self.platform = platform
    }
    public init(input: APIOperationInput) throws {
        guard input.operationID == "appStoreVersions_createInstance", input.path.isEmpty, input.query.isEmpty, input.accept == nil,
              case .object(let root)? = input.body, Set(root.keys) == ["data"],
              case .object(let data)? = root["data"], Set(data.keys) == ["type", "attributes", "relationships"], data["type"] == "appStoreVersions",
              case .object(let attrs)? = data["attributes"], Set(attrs.keys) == ["versionString", "platform"],
              case .string(let version)? = attrs["versionString"], case .string(let platform)? = attrs["platform"],
              case .object(let rels)? = data["relationships"], Set(rels.keys) == ["app"],
              case .object(let app)? = rels["app"], Set(app.keys) == ["data"],
              case .object(let link)? = app["data"], Set(link.keys) == ["type", "id"], link["type"] == "apps",
              case .string(let id)? = link["id"] else {
            throw ProtectedAPIAction.rejected("Draft creation permits only versionString, platform and the registered app relationship; no build, release schedule or inline metadata.")
        }
        try self.init(appID: id, marketingVersion: version, platform: platform)
    }
    public func operationInput() -> APIOperationInput {
        .init(operationID: "appStoreVersions_createInstance", body: ["data": ["type": "appStoreVersions",
            "attributes": ["versionString": .string(marketingVersion), "platform": .string(platform)],
            "relationships": ["app": ["data": ["type": "apps", "id": .string(appID)]]]]])
    }
}
