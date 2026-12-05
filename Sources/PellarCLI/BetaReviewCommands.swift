import ArgumentParser
import PellarASC
import PellarCore

public struct BetaReviewCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "beta-review",
        abstract: "Read App Store Connect Beta App Review metadata and submission status.",
        subcommands: [BetaReviewShowCommand.self, BetaReviewStatusCommand.self]
    )

    @OptionGroup public var global: GlobalOptions

    public init() {}
}

/// Observes the build directly, so What to Test edited after sealing cannot hide whether
/// Apple approved or rejected it.
public struct BetaReviewStatusCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "status",
        abstract: "Report one build's Beta App Review submission state."
    )

    @OptionGroup public var global: GlobalOptions
    @OptionGroup public var credentials: ASCCredentialOptions

    @Argument(help: "App Store Connect build ID.")
    public var buildId: String

    public init() {}

    public func run() async throws {
        let client = try ASCCommandSupport.makeClient(credentials: credentials)
        let submissions = try await client.listBetaReviewSubmissions(buildID: buildId)
        let payload = try BetaReviewStatusSupport.payload(
            buildID: buildId, submissions: submissions
        )
        ASCCommandSupport.emit(
            subcommand: "beta-review status", data: payload.data, human: payload.human
        )
    }
}

enum BetaReviewStatusSupport {
    static func payload(
        buildID: String,
        submissions: [ASCBetaAppReviewSubmissionResource]
    ) throws -> (data: [String: JSONValue], human: [String]) {
        guard submissions.count <= 1 else {
            throw OpsError(
                code: .remoteStateError,
                message: "Multiple Beta App Review submissions returned for the exact build; failing closed."
            )
        }

        guard let submission = submissions.first else {
            return (
                data: [
                    "buildId": .string(buildID),
                    "submissionId": .null,
                    "reviewState": .string("NOT_SUBMITTED"),
                    "submittedDate": .null,
                    "isSubmitted": .bool(false),
                    "isTerminal": .bool(false),
                    "isApproved": .bool(false),
                ],
                human: ["\(buildID)  NOT_SUBMITTED"]
            )
        }

        let linkage = submission.relationships?.build?.data
        guard linkage?.type == "builds", linkage?.id == buildID else {
            throw OpsError(
                code: .remoteStateError,
                message: "Beta App Review submission is not bound to the exact requested build; failing closed."
            )
        }

        let rawState = submission.attributes?.betaReviewState
        let knownState = rawState.flatMap(ASCBetaReviewState.init(rawValue:))
        let terminal: Bool?
        let approved: Bool?
        switch knownState {
        case .waitingForReview, .inReview:
            terminal = false
            approved = false
        case .rejected:
            terminal = true
            approved = false
        case .approved:
            terminal = true
            approved = true
        case nil:
            terminal = nil
            approved = nil
        }

        return (
            data: [
                "buildId": .string(buildID),
                "submissionId": .string(submission.id),
                "reviewState": rawState.map(JSONValue.string) ?? .null,
                "submittedDate": submission.attributes?.submittedDate
                    .map(JSONValue.string) ?? .null,
                "isSubmitted": .bool(true),
                "isTerminal": terminal.map(JSONValue.bool) ?? .null,
                "isApproved": approved.map(JSONValue.bool) ?? .null,
            ],
            human: [
                "\(buildID)  \(rawState ?? "-")  submission=\(submission.id)"
            ]
        )
    }
}

/// Shows the current values a `sync_beta_review_metadata` apply would overwrite, so an
/// agent need not ask for them or invent them.
public struct BetaReviewShowCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "show",
        abstract: """
            Show current Beta App Review detail, beta app localizations, and \
            optionally one build's What to Test.
            """
    )

    @OptionGroup public var global: GlobalOptions
    @OptionGroup public var credentials: ASCCredentialOptions

    @Option(
        name: .customLong("app"),
        help: "App Store Connect app ID whose Beta App Review detail is read."
    )
    public var app: String

    @Option(
        name: .customLong("build"),
        help: """
            Optional App Store Connect build ID. When present, the build's \
            existing What to Test locales and text are included.
            """
    )
    public var build: String?

    public init() {}

    public func run() async throws {
        let client = try ASCCommandSupport.makeClient(credentials: credentials)
        let detail = try await client.getBetaAppReviewDetail(appID: app)
        // Never carried in a plan or printed; registering it keeps every output path from leaking it.
        if let password = detail.attributes?.demoAccountPassword, !password.isEmpty {
            OpsContext.current.secretVault.registerSensitive(password)
        }
        // Beta App Review refuses a submission unless every localization has a description.
        let localizations = try await client.listBetaAppLocalizations(appID: app)
        let whatToTest: [ASCBetaBuildLocalizationResource]
        if let build {
            whatToTest = try await client.listBetaBuildLocalizations(buildID: build)
        } else {
            whatToTest = []
        }

        let payload = BetaReviewShowSupport.payload(
            detail: detail, localizations: localizations, whatToTest: whatToTest, build: build
        )
        ASCCommandSupport.emit(
            subcommand: "beta-review show", data: payload.data, human: payload.human
        )
    }
}

/// Separate so a test pins that the demo account password never reaches any output.
enum BetaReviewShowSupport {
    static func payload(
        detail: ASCBetaAppReviewDetailResource,
        localizations: [ASCBetaAppLocalizationResource],
        whatToTest: [ASCBetaBuildLocalizationResource],
        build: String?
    ) -> (data: [String: JSONValue], human: [String]) {
        let attributes = detail.attributes
        var data: [String: JSONValue] = [
            "reviewDetail": .object([
                "id": .string(detail.id),
                "contactFirstName": json(attributes?.contactFirstName),
                "contactLastName": json(attributes?.contactLastName),
                "contactEmail": json(attributes?.contactEmail),
                "contactPhone": json(attributes?.contactPhone),
                "notes": json(attributes?.notes),
                "demoAccountRequired": attributes?.demoAccountRequired
                    .map(JSONValue.bool) ?? .null,
                "demoAccountName": json(attributes?.demoAccountName),
                // Presence only. The value is a secret and is never emitted.
                "demoAccountPasswordPresent": .bool(
                    attributes?.demoAccountPassword?.isEmpty == false
                ),
            ])
        ]
        var human: [String] = [
            "review contact: \(attributes?.contactFirstName ?? "-") "
                + "\(attributes?.contactLastName ?? "-") "
                + "<\(attributes?.contactEmail ?? "-")> \(attributes?.contactPhone ?? "-")",
            "review notes: \(attributes?.notes ?? "-")",
            "demo account: required=\(attributes?.demoAccountRequired.map(String.init) ?? "-") "
                + "name=\(attributes?.demoAccountName ?? "-") "
                + "password="
                + (attributes?.demoAccountPassword?.isEmpty == false ? "present" : "absent"),
        ]

        data["betaAppLocalizations"] = .array(
            localizations.map { item in
                let description = item.attributes?.description ?? ""
                return .object([
                    "id": .string(item.id),
                    "locale": json(item.attributes?.locale),
                    "descriptionPresent": .bool(
                        !description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ),
                ])
            }
        )
        for item in localizations {
            let present = (item.attributes?.description ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            human.append(
                "beta app localization \(item.attributes?.locale ?? "-"): "
                    + "description=\(present ? "present" : "MISSING")"
            )
        }

        if let build {
            data["build"] = .string(build)
            data["whatToTest"] = .array(
                whatToTest.map { item in
                    .object([
                        "id": .string(item.id),
                        "locale": json(item.attributes?.locale),
                        "whatsNew": json(item.attributes?.whatsNew),
                    ])
                }
            )
            for item in whatToTest {
                human.append(
                    "what to test \(item.attributes?.locale ?? "-"): "
                        + "\(item.attributes?.whatsNew ?? "-")"
                )
            }
        }
        return (data, human)
    }

    private static func json(_ value: String?) -> JSONValue {
        value.map(JSONValue.string) ?? .null
    }
}
