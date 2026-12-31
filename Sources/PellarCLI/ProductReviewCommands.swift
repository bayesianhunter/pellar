import ArgumentParser
import Foundation
import PellarASC
import PellarCore
import PellarExecution

public struct ProductReviewCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "product-review", abstract: "Prepare, authorize and observe exact product-version App Review effects.",
        subcommands: [ProductReviewInspectCommand.self, ProductReviewPrepareCommand.self, ProductReviewMetadataPrepareCommand.self,
                      ProductReviewScreenshotPrepareCommand.self, ProductReviewScreenshotInspectCommand.self, ProductReviewRunCommand.self, ProductReviewStatusCommand.self])
    @OptionGroup public var global: GlobalOptions
    public init() {}
}

struct ProductReviewAccount: ParsableArguments {
    @OptionGroup var global: GlobalOptions
    @OptionGroup var credentials: ASCCredentialOptions
    @Option(name: .long, help: "Optional registered project whose credential route and app identity apply.") var project: String?
    @Option(name: .customLong("registry-directory"), help: "Explicit registry directory for the selected project; preserved in continuation arguments.") var registryDirectory: String?
    var arguments: [String] {
        get throws {
            var args = ManagedArtifacts.credentialArguments(credentials)
            let flags = try credentials.flags(project: project)
            let identity = try ASCCredentialsResolver.identity(flags: flags)
            if credentials.profile == nil, let profile = flags.localProfile, profile.identity == identity { args += ["--profile", profile.name] }
            if credentials.keyKind == nil { args += ["--key-kind", identity.kind.rawValue] }
            if credentials.keyId == nil { args += ["--key-id", identity.keyID] }
            if credentials.issuerId == nil, case .team(let issuer, _) = identity { args += ["--issuer-id", issuer] }
            if credentials.privateKey == nil, let path = ASCOverrides.effectiveEnvironment[ASCCredentialsResolver.privateKeyPathEnvironmentKey], !path.isEmpty { args += ["--private-key", path] }
            if let project { args += ["--project", project] }
            if let registryDirectory { args += ["--registry-directory", registryDirectory] }
            return args
        }
    }
    func continuation(projectID: String?) throws -> [String] {
        guard let projectID else { return try arguments }
        var selected = self
        selected.project = projectID
        return try selected.arguments
    }
    func selected(projectID: String? = nil, appID: String? = nil, action: ProductPageAction? = .submitProductVersions, submissionPolicy: ProductReviewPolicy.Binding? = nil) throws -> (ASCClient, APICredentialIdentity) {
        let flags = try credentials.flags(project: projectID ?? project)
        let identity = try ASCCredentialsResolver.identity(flags: flags)
        let route = try NativeOperationRouting(credentials: credentials, project: projectID ?? project, app: appID, lockedIdentity: identity)
        if let action { try route.validateProductReviewRoutes(action: action, identity: identity) }
        if let submissionPolicy { return (ASCClient(transport: ProductReviewPolicyTransport(base: route, binding: submissionPolicy)), identity) }
        return (ASCClient(transport: route), identity)
    }
    func policy(appID: String?, bundleID: String? = nil, projectID: String? = nil, requiresSubmission: Bool = false) throws -> (String?, String?) {
        if let projectID, let project, projectID != project {
            throw OpsError(code: .configurationError, message: "Explicit project differs from the sealed product-review project.")
        }
        return try ProductReviewPolicy.resolve(projectID: projectID ?? project, registryDirectory: registryDirectory,
            appID: appID, bundleID: bundleID, requiresSubmission: requiresSubmission)
    }
}

public struct ProductReviewInspectCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "inspect", abstract: "Discover exact owned parents and version candidates; never selects latest or writes.")
    @OptionGroup var account: ProductReviewAccount
    @Option(name: .long, help: "Exact App Store Connect app ID.") public var app: String
    @Option(name: .long, help: "List app versions, their selected build IDs and release settings for joint review on IOS, MAC_OS, TV_OS or VISION_OS.") public var platform: String?
    public init() {}
    public func run() async throws {
        let (client, _) = try account.selected(appID: app)
        let observed = try await client.getApp(id: app)
        _ = try account.policy(appID: app, bundleID: observed.attributes?.bundleId)
        let candidates = try await ProductReviewWorkflow.discover(client: client, appID: app)
        var continuation = ["pellar", "product-review", "prepare", "--app", app] + (try account.arguments)
        var questions: [JSONValue] = [["id": "product_targets", "prompt": "Which product versions should be reviewed together? Choose by product name, type and version.", "choices": .array(candidates)]]
        var versions: JSONValue = .null
        if let platform {
            guard ["IOS", "MAC_OS", "TV_OS", "VISION_OS"].contains(platform) else { throw OpsError(code: .usageError, message: "Invalid review platform.") }
            versions = .array(try await ProductReviewWorkflow.appVersionChoices(client: client, appID: app, platform: platform))
            continuation += ["--platform", platform]
            questions.append(["id": "joint_review", "prompt": "Include an app version with its selected build? The first product of each type needs both. Check the current release policy.", "choices": versions])
        } else {
            questions.append(["id": "review_platform", "prompt": "Which app platform should this submission target?"])
        }
        ASCCommandSupport.emit(subcommand: "product-review inspect", data: ["appID": .string(app), "candidates": .array(candidates), "appStoreVersions": versions, "remoteWrites": false,
            "nextAction": ["kind": "answer", "questions": .array(questions), "command": .array(continuation.map(JSONValue.string))]],
            human: ["Choose exact product/version candidates; no version was implicitly selected."])
    }
}

struct ProductReviewLocator: ParsableArguments {
    @Option(name: .customLong("plan"), help: "Explicit sealed product-review plan; mutually exclusive with managed selectors.") var plan: String?
    @Option(name: .customLong("journal"), help: "Original journal for an explicit plan.") var journal: String?
    @Option(name: .customLong("plan-hash"), help: "Exact managed plan hash.") var planHash: String?
    @Option(name: .customLong("run-id"), help: "Exact managed original run ID.") var runID: String?
    func location() throws -> ManagedArtifacts.Location { try ManagedArtifacts.resolve(lane: .productPages, planPath: plan, journalPath: journal, planHash: planHash, runID: runID) }
}

public struct ProductReviewPrepareCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "prepare", abstract: "Seal product versions for independent or joint App Review, or recover an exact original draft.")
    @OptionGroup var account: ProductReviewAccount
    @Option(name: .long, help: "Exact app ID that owns every selected product.") public var app: String
    @Option(name: .long, help: "Review platform: IOS, MAC_OS, TV_OS or VISION_OS.") public var platform: String
    @Option(name: .long, help: "Explicit kind:parentID:versionID returned by inspect; repeat for the exact target set.") public var target: [String] = []
    @Option(name: .customLong("app-store-version-id"), help: "Include this App Store version in the submission with its current release policy. Requires --build-id.") public var appVersionID: String?
    @Option(name: .customLong("build-id"), help: "Exact build already bound to --app-store-version-id. Joint review never changes this binding.") public var buildID: String?
    @Option(name: .customLong("recover-run-id"), help: "Original managed run with a known exact draft; recovery requires a new plan and grant.") public var recoverRunID: String?
    @Option(name: .long, help: "Optional explicit plan destination; default is the private managed product-pages store.") public var output: String?
    public init() {}
    public func run() async throws {
        let appVersion: ProductReviewAppVersion?
        switch (appVersionID, buildID) {
        case (nil, nil): appVersion = nil
        case let (.some(version), .some(build)) where AssetLibraryPlan.validID(version) && AssetLibraryPlan.validID(build):
            appVersion = .init(versionID: version, buildID: build)
        default: throw OpsError(code: .usageError, message: "Provide --app-store-version-id and --build-id together for joint review.")
        }
        let hinted = try account.policy(appID: app, requiresSubmission: true)
        let (probeClient, _) = try account.selected(projectID: hinted.0, appID: app, action: nil)
        let observed = try await probeClient.getApp(id: app)
        let (project, policy) = try account.policy(appID: app, bundleID: observed.attributes?.bundleId, projectID: hinted.0, requiresSubmission: true)
        let (client, identity) = try account.selected(projectID: project, appID: app)
        var recovery: (ProductPagePlan, ProductPageJournal)?
        if let recoverRunID {
            let location = try ManagedArtifacts.resolve(lane: .productPages, runID: recoverRunID)
            let plan = try ProductPageFiles.readPlan(URL(fileURLWithPath: location.planPath))
            recovery = (plan, try ProductPageJournalStore(url: URL(fileURLWithPath: location.journalPath)).load(plan: plan))
        }
        let selections: [(ProductReviewKind, String, String)]
        if let original = recovery?.0.draft.operations.first?.productReview?.snapshot, target.isEmpty {
            selections = original.targets.map { ($0.kind, $0.parentID, $0.versionID) }
        } else {
            selections = try target.map { text in
                let parts = text.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
                guard parts.count == 3, let kind = ProductReviewKind(rawValue: parts[0]), AssetLibraryPlan.validID(parts[1]), AssetLibraryPlan.validID(parts[2]) else {
                    throw OpsError(code: .usageError, message: "Select exact --target kind:parentID:versionID candidates from product-review inspect.")
                }
                return (kind, parts[1], parts[2])
            }
        }
        let context = try account.continuation(projectID: project)
        let plan: ProductPagePlan
        do {
            plan = try await ProductReviewWorkflow.prepare(client: client, appID: app, platform: platform, identity: identity,
                selections: selections, at: Date(), projectID: project, projectPolicySHA256: policy, recovery: recovery, appVersion: appVersion)
        } catch var error as OpsError {
            if case .object(var action)? = error.details?["nextAction"], case .array(let command)? = action["command"] {
                action["command"] = .array(command + context.map(JSONValue.string))
                error.details?["nextAction"] = .object(action)
            }
            throw error
        }
        let current = try account.policy(appID: app, bundleID: observed.attributes?.bundleId, projectID: project, requiresSubmission: true)
        guard current.1 == policy else { throw OpsError(code: .configurationError, message: "Product-review project policy changed during preparation; nothing was sealed.") }
        try ProductReviewCLI.publish(plan, output: output, context: context)
    }
}

public struct ProductReviewScreenshotPrepareCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "screenshot-prepare", abstract: "Seal one parent review screenshot upload; reservation, transfer and commit require a separate exact grant.")
    @OptionGroup var account: ProductReviewAccount
    @Option(name: .long, help: "Exact app ID.") public var app: String
    @Option(name: .long, help: "inAppPurchase or subscription; groups have no review screenshot.") public var kind: String
    @Option(name: .long, help: "Exact owned parent ID returned by inspect.") public var parent: String
    @Option(name: .long, help: "Absolute regular PNG/JPEG material file; Pellar seals its name, size and hashes.") public var file: String
    @Option(name: .long, help: "Optional explicit sealed plan path; default uses managed product-pages artifacts.") public var output: String?
    public init() {}
    public func run() async throws {
        guard let kind = ProductReviewKind(rawValue: kind), kind != .subscriptionGroup else { throw OpsError(code: .usageError, message: "Choose inAppPurchase or subscription for a review screenshot.") }
        let (client, identity) = try account.selected(appID: app, action: .uploadProductReviewScreenshot)
        let observed = try await client.getApp(id: app)
        _ = try account.policy(appID: app, bundleID: observed.attributes?.bundleId)
        let plan = try await ProductReviewScreenshotWorkflow.prepare(client: client, appID: app, kind: kind, parentID: parent,
            path: file, identity: identity, at: Date())
        try ProductReviewCLI.publish(plan, output: output, context: account.arguments)
    }
}

public struct ProductReviewScreenshotInspectCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "screenshot-inspect", abstract: "Read an exact parent review screenshot and processing errors without replacing it or replaying an upload.")
    @OptionGroup var account: ProductReviewAccount
    @Option(name: .long, help: "Exact owning app ID.") public var app: String
    @Option(name: .long, help: "inAppPurchase or subscription.") public var kind: String
    @Option(name: .long, help: "Exact product parent selected by Pellar discovery.") public var parent: String
    public init() {}
    public func run() async throws {
        guard let kind = ProductReviewKind(rawValue: kind), kind != .subscriptionGroup else { throw OpsError(code: .usageError, message: "Select a product kind with a review screenshot.") }
        let (client, _) = try account.selected(appID: app, action: .uploadProductReviewScreenshot)
        let record = try await client.getApp(id: app)
        _ = try account.policy(appID: app, bundleID: record.attributes?.bundleId)
        let owned = try await ProductReviewWorkflow.ownedParents(client: client, appID: app)
        guard owned[kind]?.contains(where: { $0.id == parent }) == true else { throw OpsError(code: .interactionRequired, message: "Review screenshot parent does not belong to this app.") }
        let screenshot = try await client.productReviewScreenshot(kind: kind, parentID: parent)
        let ready = screenshot.map(ProductReviewWorkflow.screenshotReady) ?? false
        var result: [String: JSONValue] = ["screenshot": screenshot?.publicJSON(extraKeys: ["assetDeliveryState", "sourceFileChecksum"]) ?? .null,
            "processingComplete": .bool(ready), "reviewApprovalVerified": false, "remoteWrites": false]
        let context = try account.arguments
        if ready {
            result["nextAction"] = ManagedArtifacts.next(["pellar", "product-review", "inspect", "--app", app] + context)
        } else if screenshot == nil {
            result["nextAction"] = ["kind": "select_material", "command": .array((["pellar", "product-review", "screenshot-prepare", "--app", app, "--kind", kind.rawValue, "--parent", parent] + context).map(JSONValue.string)), "requiredInput": "Owner-selected review screenshot file"]
        } else {
            result["nextAction"] = ["kind": "blocked", "reason": "Observe the original upload run when available. Unknown partial uploads are not replayed; replacing an existing screenshot requires a separate deletion/replacement capability, which this lane does not implement.", "command": .array((["pellar", "product-review", "screenshot-inspect", "--app", app, "--kind", kind.rawValue, "--parent", parent] + context).map(JSONValue.string))]
        }
        ASCCommandSupport.emit(subcommand: "product-review screenshot-inspect", data: result, human: ["Exact review screenshot processing read; existing assets were not replaced."])
    }
}

public struct ProductReviewMetadataPrepareCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "metadata-prepare", abstract: "Prepare an existing generic API plan for an owned product version or its draft localization; never writes Apple metadata.")
    @OptionGroup var account: ProductReviewAccount
    @Option(name: .long, help: "Exact app ID.") public var app: String
    @Option(name: .long, help: "inAppPurchase, subscription or subscriptionGroup.") public var kind: String
    @Option(name: .long, help: "Exact parent ID returned by inspect.") public var parent: String
    @Option(name: .customLong("version-id"), help: "Exact editable version ID; omit only to prepare creation of a new draft version.") public var version: String?
    @Option(name: .long, help: "Localization language when adding metadata to a draft.") public var locale: String?
    @Option(name: .long, help: "Reviewed localized display name.") public var name: String?
    @Option(name: .long, help: "Reviewed localized product description; groups do not take a description.") public var description: String?
    @Option(name: .long, help: "Optional explicit sealed API plan path; default uses managed API artifacts.") public var output: String?
    public init() {}
    public func run() async throws {
        try await prepareMetadata()
    }
    private func prepareMetadata() async throws {
        guard let kind = ProductReviewKind(rawValue: kind) else { throw OpsError(code: .usageError, message: "Unknown product kind.") }
        let (client, _) = try account.selected(appID: app, action: nil)
        let appRecord = try await client.getApp(id: app)
        _ = try account.policy(appID: app, bundleID: appRecord.attributes?.bundleId)
        let owned = try await ProductReviewWorkflow.ownedParents(client: client, appID: app)
        guard owned[kind]?.contains(where: { $0.id == parent }) == true else { throw OpsError(code: .interactionRequired, message: "Selected metadata parent does not belong to this app.") }
        let input: APIOperationInput
        if let version {
            let current = try await client.productReviewVersion(kind: kind, id: version)
            guard current.id == version, current.relationshipID(kind.rawValue) == parent, current.attribute("state") == "PREPARE_FOR_SUBMISSION",
                  let locale, let name, !locale.isEmpty, !name.isEmpty, kind == .subscriptionGroup || description?.isEmpty == false else {
                throw OpsError(code: .interactionRequired, message: "Localization creation needs the exact editable draft, locale, reviewed name and product description.")
            }
            let existing = try await client.productReviewLocalizations(kind: kind, versionID: version)
            let matches = existing.filter { $0.attribute("locale") == locale }
            guard matches.count <= 1 else { throw OpsError(code: .interactionRequired, message: "Multiple metadata localizations share this locale; no ID was guessed.") }
            var attrs: [String: JSONValue] = ["name": .string(name)]
            if kind != .subscriptionGroup, let description { attrs["description"] = .string(description) }
            let type = kind == .inAppPurchase ? "inAppPurchaseLocalizations" : kind == .subscription ? "subscriptionLocalizations" : "subscriptionGroupLocalizations"
            if let existing = matches.first {
                input = .init(operationID: type + "V2_updateInstance", path: ["id": .string(existing.id)],
                    body: ["data": ["type": .string(type), "id": .string(existing.id), "attributes": .object(attrs)]])
            } else {
                attrs["locale"] = .string(locale)
                input = .init(operationID: type + "V2_createInstance", body: ["data": ["type": .string(type), "attributes": .object(attrs),
                    "relationships": ["version": ["data": ["type": .string(kind.versionType), "id": .string(version)]]]]])
            }
        } else {
            let drafts = try await client.productReviewVersions(kind: kind, parentID: parent)
            guard !drafts.contains(where: { $0.attribute("state") == "PREPARE_FOR_SUBMISSION" }) else { throw OpsError(code: .interactionRequired, message: "An editable draft already exists; choose it through inspect instead of creating another.") }
            input = .init(operationID: kind.versionType + "_createInstance", body: ["data": ["type": .string(kind.versionType),
                "relationships": .object([kind.rawValue: ["data": ["type": .string(kind.parentType), "id": .string(parent)]]])]])
        }
        let catalog = try OfficialAPICatalog.bundled()
        let identity = try ASCCredentialsResolver.identity(flags: account.credentials.flags(project: account.project, capability: KeyCapability(rawValue: input.operationID)))
        let plan = try APIMutationPlan.create(input: input, account: identity, routingProject: account.project, at: Date(), builder: catalog.requestBuilder(),
            readback: APIMutationReadback.resolve(input, catalog: catalog))
        let location = try ManagedArtifacts.publishPlan(plan, lane: .api, planHash: plan.planHash, output: output, context: account.arguments)
        ASCCommandSupport.emit(subcommand: "product-review metadata-prepare", data: ["artifacts": location.json, "remoteWrites": false,
            "nextAction": ManagedArtifacts.next(ManagedArtifacts.command(lane: .api, group: "plan", verb: "show", location: location))],
            human: ["Prepared exact metadata API plan; creation/update and review submission require separate grants."])
    }
}

public struct ProductReviewRunCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "run", abstract: "Start, resume or reconcile the original product-pages journal; unknown writes are never replayed.")
    @OptionGroup var account: ProductReviewAccount
    @OptionGroup var locator: ProductReviewLocator
    @Option(name: .long, help: "start, resume, reconcile, or local status.") public var stage: String = "start"
    @Option(name: .long, help: "Explicit current product-pages grant; accepted only on resume.") public var authorization: String?
    public init() {}
    public func run() async throws {
        guard ["start", "resume", "reconcile", "status"].contains(stage), stage == "resume" || authorization == nil else {
            throw OpsError(code: .usageError, message: "Select a product-review run stage; --authorization belongs only to resume.")
        }
        var location = try locator.location()
        let plan = try ProductPageFiles.readPlan(URL(fileURLWithPath: location.planPath))
        try ProductReviewCLI.requireProductPlan(plan)
        let store = ProductPageJournalStore(url: URL(fileURLWithPath: location.journalPath))
        var journal: ProductPageJournal
        if stage == "start" { try AssetLibraryFiles.prepareDirectory(store.url.deletingLastPathComponent()); journal = try store.start(plan: plan, at: Date()) }
        else { journal = try store.load(plan: plan) }
        location.runID = journal.runID
        let context = ProductReviewCLI.context(plan: plan, account: account)
        if stage == "resume" || stage == "reconcile" {
            let snapshot = plan.draft.operations.first?.productReview?.snapshot
            let requiresSubmission = snapshot != nil && stage == "resume"
            let policy = try account.policy(appID: plan.draft.appID, bundleID: snapshot?.bundleID, projectID: snapshot?.projectID,
                                            requiresSubmission: requiresSubmission).1
            let binding = requiresSubmission ? snapshot.map { ProductReviewPolicy.Binding(projectID: $0.projectID,
                registryDirectory: account.registryDirectory, appID: $0.appID, bundleID: $0.bundleID, policySHA256: $0.projectPolicySHA256) } : nil
            let (client, identity) = try account.selected(projectID: snapshot?.projectID, appID: plan.draft.appID,
                action: stage == "reconcile" ? nil : (snapshot == nil ? .uploadProductReviewScreenshot : .submitProductVersions), submissionPolicy: binding)
            let grant = try authorization.map { try ProductPageFiles.readAuthorization(URL(fileURLWithPath: $0)) }
            do {
                journal = try await ProductPageExecution(client: client, identity: identity, projectPolicySHA256: policy)
                    .execute(plan: plan, store: store, authorization: grant, observeOnly: stage == "reconcile")
            } catch { throw ManagedArtifacts.withRateLimitExit(error, location: location, context: context) }
        }
        let status = journal.status(plan: plan)
        let next: JSONValue
        if status == OpsErrorCode.rateLimited.rawValue { next = ManagedArtifacts.rateLimitExit(location, context: context) }
        else if journal.finished { next = ManagedArtifacts.next(ProductReviewCLI.command("status", location: location) + context) }
        else if let effect = journal.pending(plan: plan), journal.intent(effect.id) != nil {
            next = ManagedArtifacts.next(ProductReviewCLI.command("run", location: location) + ["--stage", "reconcile"] + context)
        } else {
            next = ManagedArtifacts.next(ManagedArtifacts.command(lane: .productPages, group: "plan", verb: "authorization-template", location: location)
                + ["--action", plan.draft.operations.first!.action.rawValue] + context)
        }
        ASCCommandSupport.emit(subcommand: "product-review run", data: ["artifacts": location.json, "status": .string(status),
            "reviewApprovalVerified": false, "saleNotVerified": true, "nextAction": next,
            "continuations": .array([.array((ProductReviewCLI.command("status", location: location) + context).map(JSONValue.string))])],
            human: ["Original run \(journal.runID): \(status); approval and sale remain separate."])
    }
}

public struct ProductReviewStatusCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "status", abstract: "Read original submission/items/version or screenshot processing; no writes or inferred approval.")
    @OptionGroup var account: ProductReviewAccount
    @OptionGroup var locator: ProductReviewLocator
    public init() {}
    public func run() async throws {
        let location = try locator.location()
        let plan = try ProductPageFiles.readPlan(URL(fileURLWithPath: location.planPath))
        try ProductReviewCLI.requireProductPlan(plan)
        let journal = try ProductPageJournalStore(url: URL(fileURLWithPath: location.journalPath)).load(plan: plan)
        let snapshot = plan.draft.operations.first?.productReview?.snapshot
        let (client, identity) = try account.selected(projectID: snapshot?.projectID, appID: plan.draft.appID, action: nil)
        guard identity == (snapshot?.identity ?? plan.draft.operations.first?.reviewScreenshot?.identity) else {
            throw OpsError(code: .authorizationError, message: "Select the plan's sealed credential identity for status reads.")
        }
        let result: [String: JSONValue]
        if snapshot != nil { result = try await ProductReviewWorkflow.status(client: client, plan: plan, journal: journal) }
        else {
            let effect = plan.effects[0], evidence = journal.evidence(effect.id)
            if case .string(let id)? = evidence["resource_id"], let input = plan.draft.operations.first?.reviewScreenshot {
                let resource = try await client.productReviewScreenshotByID(kind: input.kind, id: id)
                result = ["runID": .string(journal.runID), "screenshot": resource.publicJSON(extraKeys: ["assetDeliveryState", "sourceFileChecksum"]),
                    "uploadComplete": .bool(try await ProductReviewScreenshotWorkflow.observe(client: client, input: input, evidence: evidence) != nil), "reviewApprovalVerified": false]
            } else { result = ["runID": .string(journal.runID), "status": "unknown_without_recorded_reservation_id", "automaticReservationReplayAllowed": false] }
        }
        ASCCommandSupport.emit(subcommand: "product-review status", data: result, human: ["Read exact original IDs; submission ACK, approval and availability are separate facts."])
    }
}

enum ProductReviewCLI {
    static func context(plan: ProductPagePlan, account: ProductReviewAccount) -> [String] {
        var args = ManagedArtifacts.credentialArguments(account.credentials)
        let snapshot = plan.draft.operations.first?.productReview?.snapshot
        let identity = snapshot?.identity ?? plan.draft.operations.first!.reviewScreenshot!.identity
        if account.credentials.keyKind == nil { args += ["--key-kind", identity.kind.rawValue] }
        if account.credentials.keyId == nil { args += ["--key-id", identity.keyID] }
        if account.credentials.issuerId == nil, case .team(let issuer, _) = identity { args += ["--issuer-id", issuer] }
        if let project = account.project ?? snapshot?.projectID { args += ["--project", project] }
        if let directory = account.registryDirectory { args += ["--registry-directory", directory] }
        return args
    }
    static func requireProductPlan(_ plan: ProductPagePlan) throws {
        guard plan.draft.operations.first?.productReview != nil || plan.draft.operations.first?.reviewScreenshot != nil else { throw OpsError(code: .usageError, message: "Select a product-review or review-screenshot plan.") }
    }
    static func command(_ verb: String, location: ManagedArtifacts.Location) -> [String] {
        var backend = ManagedArtifacts.command(lane: .productPages, group: "run", verb: "status", location: location)
        backend.removeFirst(4)
        return ["pellar", "product-review", verb] + backend
    }
    static func publish(_ plan: ProductPagePlan, output: String?, context: [String]) throws {
        let location = try ManagedArtifacts.publishPlan(plan, lane: .productPages, planHash: plan.planHash, output: output)
        let preview: [String]
        if let snapshot = plan.draft.operations.first?.productReview?.snapshot {
            preview = snapshot.targets.map { "\($0.kind.rawValue) parent \($0.parentID), version \($0.versionID), type \($0.productType), group \($0.groupID ?? "none")" }
                + ["App \(snapshot.appID), \(snapshot.platform), \(plan.effects.count) separately journaled writes. \(snapshot.reviewScope)"]
        } else if let image = plan.draft.operations.first?.reviewScreenshot {
            preview = ["Review screenshot \(image.fileName), \(image.fileSize) bytes, SHA256 \(image.sha256), \(image.kind.rawValue) \(image.parentID). Reserve, transfer and commit only; no review submission."]
        } else { throw OpsError(code: .usageError, message: "Not a product review plan.") }
        ASCCommandSupport.emit(subcommand: "product-review prepare", data: ["artifacts": location.json, "preview": .array(preview.map(JSONValue.string)), "remoteWrites": false,
            "customerVisible": .bool(plan.draft.operations.contains(where: ProductPagePreview.customerVisible)),
            "nextAction": ManagedArtifacts.next(command("run", location: location) + ["--stage", "start"] + context)], human: preview)
    }
}
