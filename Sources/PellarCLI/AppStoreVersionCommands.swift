import ArgumentParser
import PellarASC
import PellarExecution
import PellarCore
import Foundation

public struct AppStoreVersionsCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "app-store-versions",
        abstract: "Inspect App Store versions and independently prepare an explicitly numbered draft.",
        subcommands: [
            AppStoreVersionsListCommand.self, AppStoreDraftPrepareCommand.self, StoreCopyShowCommand.self,
            AppStoreScreenshotsShowCommand.self,
            AppStoreReviewSubmissionsCommand.self,
        ]
    )

    @OptionGroup public var global: GlobalOptions

    public init() {}
}

public struct AppStoreVersionsListCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "list",
        abstract: "List App Store version records for one marketing version."
    )

    @OptionGroup public var global: GlobalOptions
    @OptionGroup public var credentials: ASCCredentialOptions

    @Option(name: .customLong("app"), help: "App Store Connect app ID.")
    public var app: String

    @Option(
        name: .customLong("marketing-version"),
        help: "Exact marketing version, for example 1.7.1."
    )
    public var marketingVersion: String

    @Option(name: .customLong("platform"), help: "Platform filter.")
    public var platform: String = "IOS"

    public init() {}

    public func run() async throws {
        let client = try ASCCommandSupport.makeClient(credentials: credentials)
        let versions = try await client.listAppStoreVersions(
            appID: app, marketingVersion: marketingVersion, platform: platform
        )
        func optional(_ value: String?) -> JSONValue {
            guard let value else { return .null }
            return .string(value)
        }
        let items: [JSONValue] = versions.map { version in
            var object: [String: JSONValue] = ["id": .string(version.id)]
            object["versionString"] = optional(version.attributes?.versionString)
            object["platform"] = optional(version.attributes?.platform)
            object["appVersionState"] = optional(version.attributes?.appVersionState)
            object["releaseType"] = optional(version.attributes?.releaseType)
            object["buildID"] = optional(version.relationships?.build?.data?.id)
            return .object(object)
        }
        ASCCommandSupport.emit(
            subcommand: "app-store-versions list",
            data: ["items": .array(items)],
            human: versions.map { version in
                let build = version.relationships?.build?.data?.id ?? "-"
                let state = version.attributes?.appVersionState ?? "-"
                return "\(version.id)  \(version.attributes?.versionString ?? "-")  \(state)  build \(build)"
            }
        )
    }
}


public struct StoreCopyShowCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "store-copy",
        abstract: "Show the current listing and per-version store copy."
    )

    @OptionGroup public var global: GlobalOptions
    @OptionGroup public var credentials: ASCCredentialOptions

    @Option(name: .customLong("app"), help: "App Store Connect app ID.")
    public var app: String

    @Option(
        name: .customLong("marketing-version"),
        help: "Marketing version whose per-version copy to read."
    )
    public var marketingVersion: String

    @Option(name: .customLong("platform"), help: "Platform filter.")
    public var platform: String = "IOS"

    public init() {}

    public func run() async throws {
        let client = try ASCCommandSupport.makeClient(credentials: credentials)
        var listing: [JSONValue] = []
        for info in try await client.listAppInfos(appID: app) {
            for row in try await client.listAppInfoLocalizations(appInfoID: info.id) {
                var object: [String: JSONValue] = ["id": .string(row.id)]
                object["locale"] = row.attributes?.locale.map(JSONValue.string) ?? .null
                object["name"] = row.attributes?.name.map(JSONValue.string) ?? .null
                object["subtitle"] = row.attributes?.subtitle.map(JSONValue.string) ?? .null
                object["privacyPolicyUrl"] = row.attributes?.privacyPolicyUrl.map(JSONValue.string) ?? .null
                object["appInfoID"] = .string(info.id)
                object["appInfoState"] = info.attributes?.state.map(JSONValue.string) ?? .null
                object["appInfoRole"] = .string(AppStoreReleaseAdapter.appInfoRole(info))
                listing.append(.object(object))
            }
        }
        var perVersion: [JSONValue] = []
        for version in try await client.listAppStoreVersions(
            appID: app, marketingVersion: marketingVersion, platform: platform
        ) {
            for row in try await client.listAppStoreVersionLocalizations(versionID: version.id) {
                var object: [String: JSONValue] = ["id": .string(row.id)]
                object["locale"] = row.attributes?.locale.map(JSONValue.string) ?? .null
                object["keywords"] = row.attributes?.keywords.map(JSONValue.string) ?? .null
                object["whatsNew"] = row.attributes?.whatsNew.map(JSONValue.string) ?? .null
                object["description"] = row.attributes?.description.map(JSONValue.string) ?? .null
                object["promotionalText"] = row.attributes?.promotionalText.map(JSONValue.string) ?? .null
                object["supportUrl"] = row.attributes?.supportUrl.map(JSONValue.string) ?? .null
                object["marketingUrl"] = row.attributes?.marketingUrl.map(JSONValue.string) ?? .null
                object["appStoreVersionID"] = .string(version.id)
                perVersion.append(.object(object))
            }
        }
        func opt(_ value: String?) -> JSONValue {
            guard let value else { return .null }
            return .string(value)
        }
        var review: [JSONValue] = []
        for version in try await client.listAppStoreVersions(
            appID: app, marketingVersion: marketingVersion, platform: platform
        ) {
            guard let detail = try? await client.getAppStoreReviewDetail(versionID: version.id)
            else { continue }
            var object: [String: JSONValue] = ["id": .string(detail.id)]
            object["demoAccountRequired"] =
                detail.attributes?.demoAccountRequired.map { JSONValue.bool($0) } ?? .null
            object["notes"] = opt(detail.attributes?.notes)
            var attachments: [JSONValue] = []
            for item in (try? await client.listAppStoreReviewAttachments(
                reviewDetailID: detail.id
            )) ?? [] {
                var row: [String: JSONValue] = ["id": .string(item.id)]
                row["fileName"] = opt(item.attributes?.fileName)
                row["state"] = opt(item.attributes?.assetDeliveryState?.state)
                attachments.append(.object(row))
            }
            object["attachments"] = .array(attachments)
            review.append(.object(object))
        }

        ASCCommandSupport.emit(
            subcommand: "app-store-versions store-copy",
            data: ["listing": .array(listing), "version": .array(perVersion), "review": .array(review)],
            human: ["listing rows: \(listing.count)", "version rows: \(perVersion.count)"]
        )
    }
}


public struct AppStoreReviewSubmissionsCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "review-submissions",
        abstract: "Show App Store review submissions and the versions they contain."
    )

    @OptionGroup public var global: GlobalOptions
    @OptionGroup public var credentials: ASCCredentialOptions

    @Option(name: .customLong("app"), help: "Exact App Store Connect app ID.")
    var appID: String

    public init() {}

    public func run() async throws {
        let client = try ASCCommandSupport.makeClient(credentials: credentials)
        var rows: [JSONValue] = []
        var human: [String] = []
        for submission in try await client.listReviewSubmissions(appID: appID) {
            let items = try await client.listReviewSubmissionItems(submissionID: submission.id)
            var itemRows: [JSONValue] = []
            for item in items {
                var versionID = JSONValue.null
                if let id = item.relationships?.appStoreVersion?.data?.id {
                    versionID = .string(id)
                }
                var itemState = JSONValue.null
                if let value = item.attributes?.state { itemState = .string(value) }
                itemRows.append(.object([
                    "id": .string(item.id),
                    "state": itemState,
                    "appStoreVersionID": versionID,
                ]))
            }
            rows.append(.object([
                "id": .string(submission.id),
                "state": submission.attributes?.state.map(JSONValue.string) ?? .null,
                "platform": submission.attributes?.platform.map(JSONValue.string) ?? .null,
                "submittedDate": submission.attributes?.submittedDate.map(JSONValue.string) ?? .null,
                "items": .array(itemRows),
            ]))
            human.append(
                "\(submission.id)  \(submission.attributes?.state ?? "?")  "
                    + "submitted=\(submission.attributes?.submittedDate ?? "-")  items=\(items.count)"
            )
            for item in items {
                human.append(
                    "    item \(item.id) \(item.attributes?.state ?? "?") "
                        + "→ version \(item.relationships?.appStoreVersion?.data?.id ?? "-")"
                )
            }
        }
        ASCCommandSupport.emit(
            subcommand: "app-store-versions review-submissions",
            data: ["items": .array(rows)],
            human: human.isEmpty ? ["no review submissions"] : human
        )
    }
}

/// `screenshotDisplayType` is free-form, so the pixel size a slot accepts is knowable
/// only from the processed asset.
public struct AppStoreScreenshotsShowCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "screenshots",
        abstract: "Show the screenshots a version holds, by locale and device class."
    )

    @OptionGroup public var global: GlobalOptions
    @OptionGroup public var credentials: ASCCredentialOptions

    @Option(name: .customLong("app"), help: "App Store Connect app ID.")
    public var app: String

    @Option(
        name: .customLong("marketing-version"),
        help: "Marketing version whose screenshots to read."
    )
    public var marketingVersion: String

    @Option(name: .customLong("platform"), help: "Platform filter.")
    public var platform: String = "IOS"

    public init() {}

    public func run() async throws {
        let client = try ASCCommandSupport.makeClient(credentials: credentials)
        var versions: [JSONValue] = []
        for version in try await client.listAppStoreVersions(
            appID: app, marketingVersion: marketingVersion, platform: platform
        ) {
            var locales: [JSONValue] = []
            for row in try await client.listAppStoreVersionLocalizations(versionID: version.id) {
                var sets: [JSONValue] = []
                for set in try await client.listAppScreenshotSets(localizationID: row.id) {
                    var files: [JSONValue] = []
                    for shot in try await client.listAppScreenshots(setID: set.id) {
                        let attributes = shot.attributes
                        let image = attributes?.imageAsset
                        func diagnostics(_ errors: [ASCAssetDeliveryError]?) -> JSONValue {
                            .array((errors ?? []).map { error in
                                .object([
                                    "code": error.code.map(JSONValue.string) ?? .null,
                                    "description": error.description.map(JSONValue.string) ?? .null,
                                ])
                            })
                        }
                        files.append(.object([
                            "id": .string(shot.id),
                            "fileName": attributes?.fileName.map(JSONValue.string) ?? .null,
                            "fileSize": attributes?.fileSize.map { JSONValue.int(Int($0)) } ?? .null,
                            "width": image?.width.map(JSONValue.int) ?? .null,
                            "height": image?.height.map(JSONValue.int) ?? .null,
                            "deliveryState":
                                attributes?.assetDeliveryState?.state.map(JSONValue.string) ?? .null,
                            "sourceFileChecksum":
                                attributes?.sourceFileChecksum.map(JSONValue.string) ?? .null,
                            "deliveryErrors": diagnostics(attributes?.assetDeliveryState?.errors),
                            "deliveryWarnings": diagnostics(attributes?.assetDeliveryState?.warnings),
                        ]))
                    }
                    sets.append(.object([
                        "id": .string(set.id),
                        "screenshotDisplayType":
                            set.attributes?.screenshotDisplayType.map(JSONValue.string) ?? .null,
                        // Storefront display order; never sorted.
                        "screenshots": .array(files),
                    ]))
                }
                locales.append(.object([
                    "localizationID": .string(row.id),
                    "locale": row.attributes?.locale.map(JSONValue.string) ?? .null,
                    "screenshotSets": .array(sets),
                ]))
            }
            versions.append(.object([
                "appStoreVersionID": .string(version.id),
                "versionString":
                    version.attributes?.versionString.map(JSONValue.string) ?? .null,
                "appStoreState":
                    version.attributes?.appStoreState.map(JSONValue.string) ?? .null,
                "localizations": .array(locales),
            ]))
        }
        let counted = versions.reduce(into: 0) { total, _ in total += 1 }
        ASCCommandSupport.emit(
            subcommand: "app-store-versions screenshots",
            data: ["versions": .array(versions)],
            human: ["version records: \(counted)"]
        )
    }
}

public struct AppStoreDraftPrepareCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "prepare-draft",
        abstract: "Identify an existing editable draft or seal creation without a build, source change or review submission.")
    @OptionGroup public var global: GlobalOptions
    @OptionGroup public var credentials: ASCCredentialOptions
    @Option(name: .customLong("project"), help: "Registered release-enabled project whose ASC app owns this draft.") public var project: String
    @Option(name: .customLong("marketing-version"), help: "Explicit intended store version; never inferred, allocated or incremented.") public var marketingVersion: String
    @Option(name: .customLong("platform"), help: "Exact platform: IOS, MAC_OS, TV_OS or VISION_OS.") public var platform: String = "IOS"
    @Option(name: .customLong("output"), help: "New private sealed plan path; no plan is written when an exact editable draft already exists.") public var output: String
    @Option(name: .customLong("registry-directory"), help: "Absolute directory containing trusted project registry JSON files.") public var registryDirectory: String?
    public init() {}
    public func run() async throws {
        let provider = CurrentReleaseProjectPolicyProvider(registryDirectory: registryDirectory)
        let policy = try await provider.currentPolicy(projectID: project)
        guard policy.releaseEnabled, let appID = policy.ascAppID else {
            throw OpsError(code: .authorizationError, message: "Draft preparation requires an enabled project with a registered ASC app ID.")
        }
        let target = try AppStoreDraftTarget(appID: appID, marketingVersion: marketingVersion, platform: platform)
        let input = target.operationInput(), catalog = try OfficialAPICatalog.bundled(), builder = try catalog.requestBuilder()
        _ = try builder.prepare(input)
        let flags = try credentials.flags(project: project, capability: KeyCapability(rawValue: input.operationID))
        let identity = try ASCCredentialsResolver.identity(flags: flags)
        let transport: any ASCTransporting
        if let fake = ASCOverrides.transport { transport = fake }
        else {
            let resolved = try ASCCredentialsResolver.resolve(flags: flags)
            guard resolved.identity == identity else {
                throw OpsError(code: .authorizationError, message: "Credential identity changed during draft preparation.")
            }
            transport = URLSessionASCTransport(tokenProvider: ASCTokenProvider(credentials: resolved))
        }
        let context: ProtectedAPIPolicyContext
        do {
            context = try await ProtectedAPIExecution(transport: transport, catalog: catalog, projectPolicy: provider)
                .prepare(projectID: project, input: input)
        } catch let error as OpsError where error.details?["existingDraftVersionID"] != nil {
            ASCCommandSupport.emit(subcommand: "app-store-versions prepare-draft", data: ["disposition": "existing",
                "versionID": error.details!["existingDraftVersionID"]!, "appID": .string(appID), "marketingVersion": .string(marketingVersion),
                "platform": .string(platform), "remoteWrites": false, "authorized": false, "planCreated": false],
                human: ["Exact editable draft already exists. Reuse its version ID; no plan or mutation was created."])
            return
        }
        let plan = try APIMutationPlan.create(input: input, account: identity, policyContext: .protectedOperation(context), at: Date(), builder: builder)
        try APIMutationFiles.writePlan(plan, builder: builder, to: URL(fileURLWithPath: output))
        ASCCommandSupport.emit(subcommand: "app-store-versions prepare-draft", data: ["disposition": "prepared", "planHash": .string(plan.planHash),
            "output": .string(output), "appID": .string(appID), "marketingVersion": .string(marketingVersion), "platform": .string(platform),
            "effect": .string(ProtectedAPIAction.createDraftVersion.effectDescription), "remoteWrites": false, "requiresDirectConfirmation": true],
            human: [ProtectedAPIAction.createDraftVersion.effectDescription, "Review api plan show, start its journal and authorize only this draft creation."])
    }
}
