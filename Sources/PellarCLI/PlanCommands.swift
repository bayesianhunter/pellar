import ArgumentParser
import PellarCore
import Foundation

public struct PlanCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "plan",
        abstract: "Create and inspect immutable release plans.",
        subcommands: [PlanCreateCommand.self, PlanShowCommand.self, PlanValidateCommand.self, PlanScaffoldCommand.self,
                      PlanSetupReviewLoginsCommand.self]
    )

    @OptionGroup public var global: GlobalOptions

    public init() {}
}

public struct PlanCreateCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "create",
        abstract: "Validate a plan draft, bind its canonical hash, and persist it immutably."
    )

    @OptionGroup public var global: GlobalOptions

    @Option(name: .customLong("input"), help: "Path to a JSON ReleasePlanDraft.")
    public var input: String

    @Option(name: .customLong("output"), help: "New immutable plan JSON path.")
    public var output: String

    @Option(
        name: .customLong("predecessor-plan"),
        help: "Sealed predecessor plan JSON; makes this a post-upload TestFlight promotion."
    )
    public var predecessorPlanPath: String?

    @Option(
        name: .customLong("predecessor-journal"),
        help: "Sealed predecessor journal JSONL that already proved the exact remote build."
    )
    public var predecessorJournalPath: String?

    public init() {}

    public func run() throws {
        do {
            let inputURL = URL(fileURLWithPath: input)
            let outputURL = URL(fileURLWithPath: output)
            let draft = try ReleasePlanFile.readDraft(at: inputURL)
            let predecessor = try resolvedPredecessor()
            let plan = try ReleasePlanFactory.create(
                from: draft,
                predecessor: predecessor?.predecessor
            )
            try predecessor?.verify(matches: plan)
            try ReleasePlanFile.write(plan, to: outputURL)
            var data: [String: JSONValue] = [
                "planHash": .string(plan.planHash),
                "schemaVersion": .string(plan.schemaVersion),
                "path": .string(outputURL.path),
                "isPromotion": .bool(plan.isPromotion),
            ]
            if let predecessor = plan.predecessor {
                data["predecessor"] = .object(try CanonicalJSON.object(from: predecessor))
            }
            ASCCommandSupport.emit(
                subcommand: "plan create",
                data: data,
                human: ["created \(outputURL.path)", "planHash \(plan.planHash)"]
            )
        } catch {
            throw CommandFailure.map(error, action: "create plan", style: .plan)
        }
    }

    /// Derived from sealed evidence, never from draft JSON, so an agent cannot
    /// type in a Build Upload ID it did not earn.
    private func resolvedPredecessor() throws -> ResolvedPromotionPredecessor? {
        switch (predecessorPlanPath, predecessorJournalPath) {
        case (nil, nil):
            return nil
        case (let planPath?, let journalPath?):
            return try SealedJournalPromotionPredecessorResolver(
                planURL: URL(fileURLWithPath: planPath),
                journalURL: URL(fileURLWithPath: journalPath)
            ).resolve()
        default:
            throw OpsError(
                code: .usageError,
                message: "--predecessor-plan and --predecessor-journal must be supplied together."
            )
        }
    }
}

public struct PlanShowCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "show",
        abstract: "Show a validated immutable release plan."
    )

    @OptionGroup public var global: GlobalOptions

    @Argument(help: "Immutable plan JSON path.")
    public var path: String

    public init() {}

    public func run() throws {
        do {
            let plan = try ReleasePlanFile.readPlan(at: URL(fileURLWithPath: path))
            ASCCommandSupport.emit(
                subcommand: "plan show",
                data: ["plan": .object(try CanonicalJSON.object(from: plan))],
                human: [try CanonicalJSON.string(for: plan)]
            )
        } catch {
            throw CommandFailure.map(error, action: "show plan", style: .plan)
        }
    }
}

public struct PlanValidateCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "validate",
        abstract: "Verify schema compatibility, canonical hash, and release invariants."
    )

    @OptionGroup public var global: GlobalOptions

    @Argument(help: "Immutable plan JSON path.")
    public var path: String

    public init() {}

    public func run() throws {
        do {
            let plan = try ReleasePlanFile.readPlan(at: URL(fileURLWithPath: path))
            ASCCommandSupport.emit(
                subcommand: "plan validate",
                data: [
                    "valid": true,
                    "planHash": .string(plan.planHash),
                    "schemaVersion": .string(plan.schemaVersion),
                ],
                human: ["valid \(plan.planHash)"]
            )
        } catch {
            throw CommandFailure.map(error, action: "validate plan", style: .plan)
        }
    }
}

/// Maps a thrown error to the envelope error for "Could not <action>".
enum CommandFailure {
    enum Style {
        /// An unclassified failure carries one `reason`.
        case plan
        /// A journal input fault is a configuration error, and an unclassified
        /// failure carries its `issues`.
        case run
    }

    static func map(_ error: any Error, action: String, style: Style) -> OpsError {
        if let ops = error as? OpsError { return ops }
        if let configuration = CommandErrorClassification.configurationError(
            for: error, action: action
        ) { return configuration }
        if style == .run, let journal = error as? ReleaseJournalError, journal.fault == .input {
            return OpsError(
                code: .configurationError,
                message: "Could not \(action): \(journal.localizedDescription)",
                details: ["issues": .array(journal.issues.map(JSONValue.string))]
            )
        }
        // Pointing at the wrong predecessor file is the agent's own mistake to
        // fix; only unusable content is an integrity failure.
        if let predecessor = error as? PromotionPredecessorError {
            return OpsError(
                code: predecessor.fault == .input ? .configurationError : .integrityError,
                message: "Could not \(action): \(predecessor.localizedDescription)",
                details: [
                    "issues": .array(predecessor.issues.map(JSONValue.string)),
                    "reason": .string(predecessor.recoverySuggestion),
                ]
            )
        }
        return OpsError(
            code: .integrityError,
            message: "Could not \(action): \(error.localizedDescription)",
            details: unclassifiedDetails(error, style: style)
        )
    }

    private static func unclassifiedDetails(_ error: any Error, style: Style) -> [String: JSONValue] {
        let issues: [String]?
        if let plan = error as? ReleasePlanValidationError {
            issues = plan.issues
        } else if style == .run, let journal = error as? ReleaseJournalError {
            issues = journal.issues
        } else {
            issues = style == .run ? [error.localizedDescription] : nil
        }
        guard let issues else { return ["reason": .string(error.localizedDescription)] }
        return ["issues": .array(issues.map(JSONValue.string))]
    }
}
