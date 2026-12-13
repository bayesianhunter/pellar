import Foundation
import PellarCore

struct SetupProgress: Equatable, Sendable {
    enum Goal: String, CaseIterable, Sendable {
        case configure, testflight, appStore = "app-store", reports, appleAds = "apple-ads"

        var isRelease: Bool { self == .testflight || self == .appStore }
    }

    enum Stage: String, Sendable {
        case credentials, project, crashSymbols = "crash_symbols", completion, verification, complete
    }

    enum Status: String, Sendable {
        case needsAnswer = "needs_answer", needsAction = "needs_action"
        case ready, blocked, unknown, complete
    }

    enum NextAction: Equatable, Sendable {
        case answer(questions: [InitQuestion], command: [String])
        case act(actions: [JSONValue], command: [String])
        case run(command: [String])
        case blocked(reason: String, command: [String]?)

        var json: JSONValue {
            switch self {
            case .answer(let questions, let command):
                .object(["kind": "answer", "questions": .array(questions.map(\.json)),
                         "command": .array(command.map(JSONValue.string))])
            case .act(let actions, let command):
                .object(["kind": "act", "actions": .array(actions),
                         "command": .array(command.map(JSONValue.string))])
            case .run(let command):
                .object(["kind": "run", "command": .array(command.map(JSONValue.string))])
            case .blocked(let reason, let command):
                .object(["kind": "blocked", "reason": .string(reason),
                         "command": command.map { .array($0.map(JSONValue.string)) } ?? .null])
            }
        }
    }

    struct Identity: Equatable, Sendable {
        enum Provenance: String, Sendable { case configured, discovered, observed }

        let value: String
        let provenance: Provenance
        let source: String

        var json: JSONValue {
            .object(["value": .string(value), "provenance": .string(provenance.rawValue),
                     "source": .string(source)])
        }
    }

    struct Check: Equatable, Sendable {
        enum Status: String, Sendable { case pass, blocked, unknown }

        let id: String
        let status: Status
        let summary: String
        let evidence: [String: JSONValue]

        init(id: String, status: Status, summary: String, evidence: [String: JSONValue] = [:]) {
            self.id = id
            self.status = status
            self.summary = summary
            self.evidence = evidence
        }

        var json: JSONValue {
            .object(["id": .string(id), "status": .string(status.rawValue),
                     "summary": .string(summary), "evidence": .object(evidence)])
        }
    }

    let goal: Goal
    let stage: Stage
    let status: Status
    let nextAction: NextAction?
    let identity: [String: Identity]
    let checks: [Check]
    let notValidated: [String]

    init(goal: Goal = .configure, stage: Stage, status: Status, nextAction: NextAction?,
         identity: [String: Identity] = [:], checks: [Check] = [], notValidated: [String]) throws {
        try Self.require((stage == .complete) == (status == .complete),
                         "The complete stage and status must agree.")
        try Self.require(goal.isRelease || (stage != .crashSymbols && stage != .completion),
                         "Crash-symbol and completion setup require a release goal.")
        switch (status, nextAction) {
        case (.needsAnswer, .some(.answer(let questions, let command))):
            try Self.require(!questions.isEmpty, "Answer actions require questions.")
            try Self.require(Set(questions.map(\.id)).count == questions.count,
                             "Question IDs must be unique.")
            for question in questions {
                try Self.require(Self.nonempty(question.id) && Self.nonempty(question.prompt),
                                 "Questions require an ID and prompt.")
                if let options = question.options {
                    try Self.require(!options.isEmpty && options.allSatisfy(Self.nonempty)
                                     && Set(options).count == options.count,
                                     "Question options must be nonempty and unique.")
                }
            }
            try Self.validate(command)
        case (.needsAction, .some(.act(let actions, let command))):
            try Self.require(!actions.isEmpty, "Act actions require concrete actions.")
            for action in actions {
                guard case .object(let fields) = action, case .string(let kind)? = fields["kind"],
                      Self.nonempty(kind) else {
                    throw Self.invalid("Each action requires an object with a kind.")
                }
            }
            try Self.validate(command)
        case (.ready, .some(.run(let command))):
            try Self.validate(command)
        case (.blocked, .some(.blocked(let reason, let command))), (.unknown, .some(.blocked(let reason, let command))):
            try Self.require(Self.nonempty(reason), "Blocked or unknown progress requires a reason.")
            if let command { try Self.validate(command) }
        case (.complete, nil):
            try Self.require(!checks.isEmpty && checks.allSatisfy { $0.status == .pass },
                             "Complete setup requires applicable passing checks.")
        default:
            throw Self.invalid("Status and next action do not agree.")
        }
        try Self.require(Set(checks.map(\.id)).count == checks.count, "Check IDs must be unique.")
        for check in checks {
            try Self.require(Self.nonempty(check.id) && Self.nonempty(check.summary),
                             "Checks require an ID and summary.")
        }
        for (name, fact) in identity {
            try Self.require(Self.nonempty(name) && Self.nonempty(fact.value) && Self.nonempty(fact.source),
                             "Identity facts require a name, value and source.")
        }
        try Self.require(notValidated.allSatisfy(Self.nonempty)
                         && Set(notValidated).count == notValidated.count,
                         "Unvalidated scopes must be nonempty and unique.")
        self.goal = goal
        self.stage = stage
        self.status = status
        self.nextAction = nextAction
        self.identity = identity
        self.checks = checks
        self.notValidated = notValidated
    }

    // Callers supply every applicable check for the goal; omitted checks cannot be inferred here.
    static func verification(goal: Goal = .configure, identity: [String: Identity] = [:],
                             checks: [Check], notValidated: [String], retryCommand: [String]? = nil) throws -> Self {
        let blocked = checks.filter { $0.status == .blocked }
        let unknown = checks.filter { $0.status == .unknown }
        let status: Status
        let next: NextAction?
        if !blocked.isEmpty {
            status = .blocked
            next = .blocked(reason: blocked.map(\.summary).joined(separator: "; "), command: retryCommand)
        } else if checks.isEmpty || !unknown.isEmpty {
            status = .unknown
            next = .blocked(reason: checks.isEmpty ? "No applicable setup checks were supplied."
                            : unknown.map(\.summary).joined(separator: "; "), command: retryCommand)
        } else {
            status = .complete
            next = nil
        }
        return try .init(goal: goal, stage: status == .complete ? .complete : .verification,
                         status: status, nextAction: next, identity: identity,
                         checks: checks, notValidated: notValidated)
    }

    var json: JSONValue {
        .object(["goal": .string(goal.rawValue), "stage": .string(stage.rawValue),
                 "status": .string(status.rawValue), "nextAction": nextAction?.json ?? .null,
                 "identity": .object(identity.mapValues(\.json)), "checks": .array(checks.map(\.json)),
                 "notValidated": .array(notValidated.map(JSONValue.string))])
    }

    private static func nonempty(_ value: String) -> Bool {
        !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    // An argv hint is never a shell script or an execution grant.
    private static func validate(_ command: [String]) throws {
        try require(command.first.map(nonempty) == true && !command.contains { $0.contains("\0") },
                    "Continuation commands require an executable and NUL-free arguments.")
    }

    private static func require(_ condition: Bool, _ message: String) throws {
        guard condition else { throw invalid(message) }
    }

    private static func invalid(_ message: String) -> OpsError {
        .init(code: .internalError, message: "Invalid setup progress: " + message)
    }
}
