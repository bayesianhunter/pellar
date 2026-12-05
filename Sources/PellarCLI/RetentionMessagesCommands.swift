import ArgumentParser
import Foundation
import PellarASC
import PellarCore
import PellarExecution

public struct RetentionMessagesCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "retention-messages",
        abstract: "Inspect ASC retention messages and prepare exact content-bound review; configuration reuses api plan/run and Asset Library.",
        subcommands: [RetentionMessagesListCommand.self, RetentionMessagesShowCommand.self,
                      RetentionMessagesReviewPrepareCommand.self, RetentionMessagesReviewStatusCommand.self])
    @OptionGroup public var global: GlobalOptions
    public init() {}
}

public struct RetentionMessagesListCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "list", abstract: "Read every retention message owned by one exact app.")
    @OptionGroup public var global: GlobalOptions
    @OptionGroup public var credentials: ASCCredentialOptions
    @Option(name: .customLong("app"), help: "Exact ASC app ID.") public var appID: String
    public init() {}
    public func run() async throws {
        let items = try await ASCCommandSupport.makeClient(credentials: credentials).retentionMessages(appID: appID)
        ASCCommandSupport.emit(subcommand: "retention-messages list", data: ["items": .array(items.map(\.publicJSON)), "remoteWrites": false], human: items.map(\.id))
    }
}

public struct RetentionMessagesShowCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "show", abstract: "Read all versions, localized copy and subscription associations; never implicitly select the latest draft.")
    @OptionGroup public var global: GlobalOptions
    @OptionGroup public var credentials: ASCCredentialOptions
    @Option(name: .customLong("app"), help: "Exact ASC app ID.") public var appID: String
    @Option(name: .customLong("message"), help: "Exact retention message ID owned by this app.") public var messageID: String
    public init() {}
    public func run() async throws {
        let client = try ASCCommandSupport.makeClient(credentials: credentials)
        guard try await client.retentionMessages(appID: appID).contains(where: { $0.id == messageID && $0.type == "retentionMessages" }) else {
            throw OpsError(code: .integrityError, message: "Message does not belong to the selected app.")
        }
        var versions: [JSONValue] = []
        for version in try await client.retentionVersions(messageID: messageID) {
            guard version.type == "retentionMessageVersions", version.relationshipID("retentionMessage") == messageID else {
                throw OpsError(code: .integrityError, message: "Retention version ownership is inconsistent.")
            }
            let copy = try await client.retentionLocalizations(versionID: version.id)
            versions.append(.object(["version": version.publicJSON, "localizations": .array(copy.map { $0.publicJSON(extraKeys: ["header", "body"]) })]))
        }
        let subscriptions = try await client.retentionSubscriptions(messageID: messageID)
        ASCCommandSupport.emit(subcommand: "retention-messages show", data: ["appID": .string(appID), "messageID": .string(messageID),
            "versions": .array(versions), "subscriptions": .array(subscriptions.map { $0.publicJSON(extraKeys: ["name", "productId"]) }),
            "remoteWrites": false, "customerVisibility": "not_verified"], human: ["Retention versions and copy read; choose the exact editable version before authoring or review."])
    }
}

public struct RetentionMessagesReviewPrepareCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "review-prepare", abstract: "Seal exact retention content and fresh ownership/readiness for independent review; no Apple writes.")
    @OptionGroup public var global: GlobalOptions
    @OptionGroup public var credentials: ASCCredentialOptions
    @Option(name: .customLong("app"), help: "Exact ASC app ID.") public var appID: String
    @Option(name: .customLong("message-version"), help: "Exact editable retention message version ID, never an App Store binary version.") public var versionID: String
    @Option(name: .long, help: "Review platform: IOS, MAC_OS, TV_OS or VISION_OS.") public var platform: String
    @Option(name: .long, help: "Optional immutable plan path; otherwise use private product-pages storage keyed by the full plan hash.") public var output: String?
    @Option(name: .customLong("existing-submission"), help: "Optional exact never-submitted READY_FOR_REVIEW draft to adopt with fresh authorization; requires --existing-item.") public var existingSubmission: String?
    @Option(name: .customLong("existing-item"), help: "Exact item containing only this retention version in --existing-submission.") public var existingItem: String?
    public init() {}
    public func run() async throws {
        guard (existingSubmission == nil) == (existingItem == nil) else { throw OpsError(code: .usageError, message: "Existing review recovery needs both submission and item IDs.") }
        let plan = try await RetentionMessageWorkflow.prepare(client: ASCCommandSupport.makeClient(credentials: credentials),
            appID: appID, versionID: versionID, platform: platform, submissionID: existingSubmission, itemID: existingItem, at: Date())
        let location = try ManagedArtifacts.publishPlan(plan, lane: .productPages, planHash: plan.planHash, output: output,
            context: ManagedArtifacts.credentialArguments(credentials))
        ASCCommandSupport.emit(subcommand: "retention-messages review-prepare", data: ["plan": try JSONValue.fromEncodable(plan),
            "artifacts": location.json, "preview": .array(ProductPagePreview.lines(plan).map(JSONValue.string)),
            "remoteWrites": false, "nextAction": ManagedArtifacts.next(ManagedArtifacts.command(lane: .productPages, group: "plan", verb: "show", location: location))],
            human: ProductPagePreview.lines(plan))
    }
}

public struct RetentionMessagesReviewStatusCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "review-status", abstract: "Read the original run's exact review and retention version states, keeping submission and approval distinct.")
    @OptionGroup public var global: GlobalOptions
    @OptionGroup public var credentials: ASCCredentialOptions
    @OptionGroup public var selection: ManagedArtifactOptions
    public init() {}
    public func run() async throws {
        let location = try selection.resolve(lane: .productPages, context: ManagedArtifacts.credentialArguments(credentials))
        let plan = try ProductPageFiles.readPlan(URL(fileURLWithPath: location.planPath))
        let journal = try ProductPageJournalStore(url: URL(fileURLWithPath: location.journalPath)).load(plan: plan)
        guard let op = plan.draft.operations.first, op.action == .submitRetentionMessage,
              let effect = plan.effects.first else { throw OpsError(code: .usageError, message: "Select the original retention review run.") }
        let evidence = journal.completed(effect.id)?.evidence ?? journal.evidence(effect.id)
        guard case .string(let submissionID)? = evidence["submission_id"], case .string(let itemID)? = evidence["item_id"] else {
            ASCCommandSupport.emit(subcommand: "retention-messages review-status", data: ["status": "unknown", "remoteWrites": false, "artifacts": location.json,
                "nextAction": ManagedArtifacts.next(ManagedArtifacts.command(lane: .productPages, group: "run", verb: "reconcile", location: location))], human: ["Exact review IDs are not recorded; reconcile without replay."]); return
        }
        let client = try ASCCommandSupport.makeClient(credentials: credentials)
        let submission = try await client.getReviewSubmission(id: submissionID, includeApp: true)
        guard submission.type == "reviewSubmissions", submission.id == submissionID,
              submission.relationshipID("app") == plan.draft.appID, submission.attribute("platform") == op.platform,
              try await RetentionMessageWorkflow.onlyItem(client: client, submissionID: submissionID, itemID: itemID, versionID: op.retentionReview!.versionID) else {
            throw OpsError(code: .integrityError, message: "Recorded retention review identity or content membership differs.")
        }
        let version = try await client.retentionResource("retentionMessageVersions", id: op.retentionReview!.versionID, include: "retentionMessage")
        guard version.type == "retentionMessageVersions", version.id == op.retentionReview!.versionID,
              version.relationshipID("retentionMessage") == op.retentionReview!.messageID else { throw OpsError(code: .integrityError, message: "Retention version identity changed.") }
        ASCCommandSupport.emit(subcommand: "retention-messages review-status", data: ["artifacts": location.json, "nextAction": .null,
            "continuations": .object(["status": .array((["pellar", "retention-messages", "review-status", "--plan", location.planPath,
                "--journal", location.journalPath] + ManagedArtifacts.credentialArguments(credentials)).map(JSONValue.string))]),
            "submissionID": .string(submissionID),
            "submissionState": submission.attributes?["state"] ?? .null, "retentionVersion": version.publicJSON,
            "versionApproved": version.attribute("state").map { .bool($0 == "APPROVED") } ?? .null, "customerVisibility": "not_verified", "remoteWrites": false],
            human: ["Submission and version approval observed independently; subscriber display is not verified."])
    }
}
