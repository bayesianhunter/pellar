import ArgumentParser
import Foundation
import PellarASC
import PellarCore

/// Every option here takes a value, so each name must also appear in
/// `KnownValueOptions` or the pre-parse scans misread its value as a flag.
public struct ASCCredentialOptions: ParsableArguments {
    @Option(name: .customLong("key-kind"), help: "Credential key kind: team or individual (or env ASC_KEY_KIND; selected profiles carry a kind, an issuer implies team, otherwise the key's AuthKey_/ApiKey_ filename decides).")
    public var keyKind: String?

    @Option(
        name: .customLong("issuer-id"),
        help: "App Store Connect API issuer ID (or env ASC_ISSUER_ID)."
    )
    public var issuerId: String?

    @Option(
        name: .customLong("key-id"),
        help: "App Store Connect API key ID (or env ASC_KEY_ID)."
    )
    public var keyId: String?

    @Option(
        name: .customLong("private-key"),
        help: "Path to the .p8 private key (or env ASC_PRIVATE_KEY_PATH; default: ~/.appstoreconnect/private_keys/AuthKey_<keyID>.p8)."
    )
    public var privateKey: String?

    @Option(
        name: .customLong("profile"),
        help: "Credential profile from local configuration (default: project capability route, global capability route, project profile, default profile)."
    )
    public var profile: String?

    public init() {}

    /// Setup echoes these selectors in its next command, including on an offline preview.
    func validateSetupSelectors() throws {
        if let profile { try ProfileName.require(profile) }
        for value in [keyKind, issuerId, keyId, privateKey].compactMap({ $0 }) {
            guard !LocalConfiguration.containsSecretMaterial(value),
                  !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
                throw OpsError(code: .usageError, message: "Credential options take identifiers and a key file path. Do not pass secret values.")
            }
        }
    }

    /// Flags plus the local configuration's selected profile, the lowest-priority identifier source.
    func flags(project: String? = nil, capability: KeyCapability? = nil) throws -> ASCCredentialFlags {
        let kind = try keyKind.map { value in
            guard let kind = APICredentialIdentity.Kind(rawValue: value) else {
                throw OpsError(code: .usageError, message: "--key-kind must be team or individual.")
            }
            return kind
        }
        var flags = ASCCredentialFlags(keyKind: kind, issuerID: issuerId, keyID: keyId, privateKeyPath: privateKey)
        guard let local = try LocalConfiguration.loadIfPresent() else {
            if let profile {
                throw OpsError(code: .configurationError,
                    message: "--profile \(profile) needs a local configuration; run pellar init.")
            }
            return flags
        }
        let environment = ASCOverrides.effectiveEnvironment
        let explicitConfig = environment[ASCCredentialsResolver.configurationPathEnvironmentKey]?.isEmpty == false
        func supplied(_ flag: String?, _ environmentKey: String) -> Bool {
            flag?.isEmpty == false || environment[environmentKey]?.isEmpty == false
        }
        let rawKind = kind ?? environment[ASCCredentialsResolver.kindEnvironmentKey].flatMap(APICredentialIdentity.Kind.init(rawValue:))
        let rawTeam = rawKind == .team || issuerId?.isEmpty == false
            || (profile == nil && rawKind == nil && environment[ASCCredentialsResolver.issuerEnvironmentKey]?.isEmpty == false)
        let completeOverride = supplied(keyId, ASCCredentialsResolver.keyEnvironmentKey)
            && supplied(privateKey, ASCCredentialsResolver.privateKeyPathEnvironmentKey)
            && (rawKind == .individual || (rawTeam && supplied(issuerId, ASCCredentialsResolver.issuerEnvironmentKey)))
        // Never open a lower-priority profile file when none of its values would be used.
        if explicitConfig || completeOverride { return flags }
        flags.localProfile = try local.configuration.credentialProfile(
            explicit: profile, project: project, capability: capability)
        return flags
    }
}

/// `--limit` counts items across pages; `--cursor` resumes from a previous `pagination.nextCursor`.
public struct PagingOptions: ParsableArguments {
    /// A documented contract value: five full ASC pages. It also keeps the
    /// page-budget arithmetic far from `Int` overflow.
    public static let maxLimit = 1000

    @Option(
        name: .customLong("limit"),
        help: "Maximum number of items to return, following pages as needed (1–\(PagingOptions.maxLimit), default 50)."
    )
    public var limit: Int = 50

    @Option(
        name: .customLong("cursor"),
        help: "Opaque resume token from a previous result's pagination.nextCursor."
    )
    public var cursor: String?

    public init() {}

    public func validate() throws {
        guard limit >= 1, limit <= Self.maxLimit else {
            throw ValidationError("--limit must be between 1 and \(Self.maxLimit).")
        }
    }
}

enum ASCCommandSupport {
    static func makeClient(credentials: ASCCredentialOptions, project: String? = nil,
        capability: KeyCapability? = nil) throws -> ASCClient {
        if let routed = try nativeRouting(credentials: credentials, project: project, app: nil, fallbackCapability: capability) {
            return ASCClient(transport: routed)
        }
        if let transport = ASCOverrides.transport {
            return ASCClient(transport: transport)
        }
        return try makeClient(flags: credentials.flags(project: project, capability: capability))
    }

    static func nativeRouting(credentials: ASCCredentialOptions, project: String?, app: String?, fallbackCapability: KeyCapability? = nil) throws -> NativeOperationRouting? {
        // A synthetic wire with no configured identity is the offline adapter boundary.
        if ASCOverrides.transport != nil {
            guard let env = ASCOverrides.environment, env["HOME"] != nil || env["PELLAR_CONFIG"] != nil else { return nil }
            guard let config = try LocalConfiguration.loadIfPresent(), !config.configuration.profiles.isEmpty else { return nil }
        }
        return try .init(credentials: credentials, project: project, app: app, fallbackCapability: fallbackCapability)
    }

    static func releaseClient(credentials: ASCCredentialOptions, project: String?, app: String) throws
        -> (ASCClient, NativeOperationRouting?) {
        if let route = try nativeRouting(credentials: credentials, project: project, app: app) {
            return (ASCClient(transport: route), route)
        }
        guard let wire = ASCOverrides.transport else {
            throw OpsError(code: .configurationError, message: "Release signing identity is unavailable.")
        }
        return (ASCClient(transport: wire), nil)
    }

    static func makeClient(flags: ASCCredentialFlags) throws -> ASCClient {
        if let transport = ASCOverrides.transport {
            return ASCClient(transport: transport)
        }
        let resolved = try ASCCredentialsResolver.resolve(flags: flags)
        return ASCClient(
            transport: URLSessionASCTransport(tokenProvider: ASCTokenProvider(credentials: resolved))
        )
    }

    /// One envelope on stdout in `--json` mode, the human lines otherwise.
    static func emit(subcommand: String, data: [String: JSONValue], human: [String]) {
        let context = OpsContext.current
        if context.mode.json {
            let envelope = Envelope.success(
                command: "\(context.toolName) \(subcommand)",
                data: data
            )
            context.channels.out(EnvelopeEncoding.encode(envelope))
        } else {
            for line in human {
                context.channels.out(line)
            }
        }
    }

    // MARK: - Contract-frozen data payload shapes

    static func paginationJSON(_ pagination: ASCPagination) -> JSONValue {
        .object([
            "count": .int(pagination.count),
            "hasMore": .bool(pagination.hasMore),
            "nextCursor": pagination.nextCursor.map(JSONValue.string) ?? .null,
        ])
    }

    static func appJSON(_ app: ASCAppResource) -> JSONValue {
        .object([
            "id": .string(app.id),
            "name": optional(app.attributes?.name),
            "bundleId": optional(app.attributes?.bundleId),
            "sku": optional(app.attributes?.sku),
            "primaryLocale": optional(app.attributes?.primaryLocale),
        ])
    }

    static func sandboxTesterJSON(_ tester: ASCSandboxTesterResource) -> JSONValue {
        .object([
            "id": .string(tester.id),
            "firstName": optional(tester.attributes?.firstName),
            "lastName": optional(tester.attributes?.lastName),
            "accountName": optional(tester.attributes?.acAccountName),
            "territory": optional(tester.attributes?.territory),
            "applePayCompatible": tester.attributes?.applePayCompatible.map(JSONValue.bool) ?? .null,
            "interruptPurchases": tester.attributes?.interruptPurchases.map(JSONValue.bool) ?? .null,
            "subscriptionRenewalRate": optional(tester.attributes?.subscriptionRenewalRate),
        ])
    }

    static func buildJSON(_ build: ASCBuildResource) -> JSONValue {
        .object([
            "id": .string(build.id),
            "version": optional(build.attributes?.version),
            "processingState": optional(build.attributes?.processingState),
            "uploadedDate": optional(build.attributes?.uploadedDate),
            "expired": build.attributes?.expired.map(JSONValue.bool) ?? .null,
            "minOsVersion": optional(build.attributes?.minOsVersion),
        ])
    }

    static func betaGroupJSON(
        _ group: ASCBetaGroupResource,
        scopedAppID: String? = nil,
        appScopeEvidence: String? = nil
    ) -> JSONValue {
        let isInternal = group.attributes?.isInternalGroup
        let accessToAllBuilds = group.attributes?.hasAccessToAllBuilds
        // Shared with `plan scaffold`, so what is shown as eligible is exactly what may enter a plan.
        let status = BetaGroupEligibility.classify(
            isInternalGroup: isInternal, hasAccessToAllBuilds: accessToAllBuilds
        )
        let audience = BetaGroupEligibility.observedAudience(isInternalGroup: isInternal)
        let distribution = status.distribution
            ?? (status.planEligibility == "unsupported" ? "manual" : nil)
        let planEligibility = status.planEligibility
        let planBlocker = status.planBlocker
        return .object([
            "id": .string(group.id),
            "appId": optional(scopedAppID ?? group.relationships?.app?.data?.id),
            "appScopeEvidence": optional(appScopeEvidence),
            "name": optional(group.attributes?.name),
            "isInternalGroup": isInternal.map(JSONValue.bool) ?? .null,
            "hasAccessToAllBuilds": accessToAllBuilds.map(JSONValue.bool) ?? .null,
            "audience": optional(audience),
            "distribution": optional(distribution),
            "planEligibility": .string(planEligibility),
            "planBlocker": optional(planBlocker),
            "configuration": .object(group.configuration),
            "publicLink": optional(group.attributes?.publicLink),
        ])
    }

    static func reportRequestJSON(_ item: ASCAnalyticsReportRequestResource) -> JSONValue {
        .object(["id": .string(item.id), "accessType": optional(item.attributes?.accessType), "stoppedDueToInactivity": item.attributes?.stoppedDueToInactivity.map(JSONValue.bool) ?? .null])
    }

    static func analyticsReportJSON(_ item: ASCAnalyticsReportResource) -> JSONValue {
        .object(["id": .string(item.id), "name": optional(item.attributes?.name), "category": optional(item.attributes?.category)])
    }

    static func reportInstanceJSON(_ item: ASCAnalyticsReportInstanceResource) -> JSONValue {
        .object(["id": .string(item.id), "granularity": optional(item.attributes?.granularity), "processingDate": optional(item.attributes?.processingDate)])
    }

    static func reportSegmentJSON(_ item: ASCAnalyticsReportSegmentResource, responseOrdinal: Int?) -> JSONValue {
        if let signedURL = item.attributes?.url {
            OpsContext.current.secretVault.register(signedURL)
        }
        return .object([
            "id": .string(item.id), "responseOrdinal": responseOrdinal.map(JSONValue.int) ?? .null,
            "sizeInBytes": item.attributes?.sizeInBytes.flatMap(Int.init(exactly:)).map(JSONValue.int) ?? .null,
            "appleChecksum": item.attributes?.checksum.map { .object(["algorithm": .string("MD5"), "value": .string($0)]) } ?? .null,
            "hasDownloadUrl": .bool(item.attributes?.url != nil),
        ])
    }

    static func requireUnique(_ ids: [String], noun: String) throws {
        guard Set(ids).count == ids.count else { throw OpsError(code: .remoteStateError, message: "Duplicate \(noun) IDs returned by App Store Connect; failing closed.") }
    }

    static func validateBetaGroupScope(
        _ group: ASCBetaGroupResource,
        appID: String,
        relationshipRequired: Bool
    ) throws {
        guard let linkage = group.relationships?.app?.data else {
            if relationshipRequired {
                throw OpsError(
                    code: .remoteStateError,
                    message: "Beta group \(group.id) did not include the required app relationship."
                )
            }
            return
        }
        guard linkage.type == "apps", linkage.id == appID else {
            throw OpsError(
                code: .remoteStateError,
                message: "Beta group \(group.id) does not belong to expected app \(appID)."
            )
        }
    }

    static func appLine(_ app: ASCAppResource) -> String {
        [
            app.id,
            app.attributes?.bundleId ?? "-",
            app.attributes?.name ?? "-",
        ].joined(separator: "  ")
    }

    static func sandboxTesterLine(_ tester: ASCSandboxTesterResource) -> String {
        [
            tester.id,
            tester.attributes?.acAccountName ?? "-",
            tester.attributes?.territory ?? "-",
            tester.attributes?.interruptPurchases.map(String.init) ?? "-",
        ].joined(separator: "  ")
    }

    static func buildLine(_ build: ASCBuildResource) -> String {
        [
            build.id,
            build.attributes?.version ?? "-",
            build.attributes?.processingState ?? "-",
            build.attributes?.uploadedDate ?? "-",
        ].joined(separator: "  ")
    }

    static func betaGroupLine(_ group: ASCBetaGroupResource) -> String {
        let data = betaGroupJSON(group)
        guard case .object(let fields) = data else { return group.id }
        func string(_ key: String) -> String {
            guard case .string(let value)? = fields[key] else { return "-" }
            return value
        }
        return [
            group.id, string("name"), string("audience"), string("distribution"),
            string("planEligibility"),
        ]
            .joined(separator: "  ")
    }

    static func paginationLine(_ pagination: ASCPagination) -> String {
        var line = "\(pagination.count) item(s)"
        if pagination.hasMore, let cursor = pagination.nextCursor {
            line += ", more available (resume with --cursor \(cursor))"
        }
        return line
    }

    private static func optional(_ value: String?) -> JSONValue {
        value.map(JSONValue.string) ?? .null
    }
}
