import Foundation
@testable import PellarCLI
import PellarCore
import Testing

@Suite("Unified setup progress")
struct SetupProgressTests {
    private let command = ["pellar", "init", "--project", "sample", "--checkout", "/Apps/My App", "--json", "--non-interactive"]
    private let question = InitQuestion(id: "default_profile", prompt: "Choose the intended profile.", options: ["default", "analytics"])
    private let scopes = ["upload", "submit", "release", "signing_permission"]
    private var passed: SetupProgress.Check {
        .init(id: "asc_read", status: .pass, summary: "The selected identity can read the exact app.",
              evidence: ["appID": "6400000001", "method": "GET"])
    }

    @Test("answer actions reuse question encoding and retain argv boundaries without parallel completion fields")
    func questionProjection() throws {
        let progress = try SetupProgress(stage: .credentials, status: .needsAnswer,
            nextAction: .answer(questions: [question], command: command), notValidated: scopes)
        guard case .object(let fields) = progress.json, case .object(let action)? = fields["nextAction"] else {
            Issue.record("Missing setup projection"); return
        }
        #expect(fields["goal"] == "configure" && fields["stage"] == "credentials" && fields["status"] == "needs_answer")
        #expect(action == ["kind": "answer", "questions": .array([question.json]), "command": .array(command.map(JSONValue.string))])
        #expect(Set(fields.keys) == Set(["goal", "stage", "status", "nextAction", "identity", "checks", "notValidated"]))
        let bytes = try CanonicalJSON.data(for: progress.json)
        #expect(try JSONDecoder().decode(JSONValue.self, from: bytes) == progress.json)
    }

    @Test("each goal keeps its exact wire spelling", arguments: SetupProgress.Goal.allCases)
    func goalEncoding(goal: SetupProgress.Goal) throws {
        let progress = try SetupProgress.verification(goal: goal, checks: [passed], notValidated: scopes)
        guard case .object(let fields) = progress.json else { Issue.record("Missing setup object"); return }
        #expect(fields["goal"] == .string(goal.rawValue))
        #expect(progress.status == .complete && progress.stage == .complete && fields["nextAction"] == .null)
        #expect(SetupProgress.Goal.appStore.rawValue == "app-store")
    }

    @Test("integration actions and safe local continuations have one successor")
    func actionAndRunEncoding() throws {
        let actions: [JSONValue] = [["kind": "create_keychain_item", "service": "com.pellar.sentry.example", "account": "pellar"]]
        let pending = try SetupProgress(goal: .testflight, stage: .crashSymbols, status: .needsAction,
            nextAction: .act(actions: actions, command: command), notValidated: scopes)
        let ready = try SetupProgress(stage: .verification, status: .ready,
            nextAction: .run(command: ["pellar", "doctor", "--json"]), notValidated: scopes)
        #expect(pending.nextAction?.json == .object(["kind": "act", "actions": .array(actions), "command": .array(command.map(JSONValue.string))]))
        #expect(ready.nextAction?.json == ["kind": "run", "command": ["pellar", "doctor", "--json"]])
    }

    @Test("identity provenance and read evidence never promote configured expectations or remove unvalidated writes")
    func evidenceBoundaries() throws {
        let facts: [String: SetupProgress.Identity] = [
            "expectedTeamID": .init(value: "ABCDE12345", provenance: .configured, source: "project registry"),
            "scheme": .init(value: "Sample", provenance: .discovered, source: "shared scheme"),
            "ascAppID": .init(value: "6400000001", provenance: .observed, source: "GET /v1/apps/6400000001")
        ]
        let progress = try SetupProgress.verification(identity: facts, checks: [passed], notValidated: scopes)
        guard case .object(let fields) = progress.json else { Issue.record("Missing setup object"); return }
        #expect(progress.identity == facts && progress.notValidated == scopes)
        #expect(fields["identity"] == .object(facts.mapValues(\.json)))
        #expect(fields["checks"] == .array([passed.json]))
        #expect(fields["notValidated"] == .array(scopes.map(JSONValue.string)))
        #expect(passed.json == ["id": "asc_read", "status": "pass", "summary": .string(passed.summary),
                               "evidence": ["appID": "6400000001", "method": "GET"]])
    }

    @Test("a blocked check wins over unknown while all original evidence remains")
    func blockedVerification() throws {
        let checks: [SetupProgress.Check] = [
            passed,
            .init(id: "checkout", status: .blocked, summary: "Checkout has uncommitted changes.", evidence: ["dirty": true]),
            .init(id: "network", status: .unknown, summary: "Request timed out.", evidence: ["errorCode": "transport_error"])
        ]
        let progress = try SetupProgress.verification(checks: checks, notValidated: scopes, retryCommand: command)
        #expect(progress.stage == .verification && progress.status == .blocked)
        #expect(progress.nextAction == .blocked(reason: checks[1].summary, command: command))
        #expect(progress.checks == checks)
    }

    @Test("unknown observations and an empty check set never become complete")
    func unknownVerification() throws {
        let unknown = SetupProgress.Check(id: "network", status: .unknown, summary: "Read response unavailable.")
        let progress = try SetupProgress.verification(checks: [passed, unknown], notValidated: scopes)
        let empty = try SetupProgress.verification(checks: [], notValidated: scopes)
        #expect(progress.status == .unknown && progress.stage == .verification)
        #expect(progress.nextAction?.json == ["kind": "blocked", "reason": .string(unknown.summary), "command": .null])
        #expect(empty.status == .unknown && empty.nextAction != nil)
    }

    @Test("status and next action mismatches are rejected")
    func conflictingActions() {
        let pairs: [(SetupProgress.Status, SetupProgress.NextAction?)] = [
            (.needsAnswer, .run(command: command)), (.needsAction, .answer(questions: [question], command: command)),
            (.ready, nil), (.blocked, .run(command: command)), (.unknown, nil),
            (.complete, .blocked(reason: "Not complete.", command: nil))
        ]
        for (status, action) in pairs {
            #expect(throws: OpsError.self) {
                try SetupProgress(stage: status == .complete ? .complete : .credentials,
                    status: status, nextAction: action, checks: [passed], notValidated: scopes)
            }
        }
    }

    @Test("complete requires passing checks, the complete stage and no continuation")
    func completeInvariants() {
        let statuses: [SetupProgress.Check.Status] = [.blocked, .unknown]
        for checkStatus in statuses {
            #expect(throws: OpsError.self) {
                try SetupProgress(stage: .complete, status: .complete, nextAction: nil,
                    checks: [.init(id: "required", status: checkStatus, summary: "Required check is unresolved.")], notValidated: scopes)
            }
        }
        #expect(throws: OpsError.self) {
            try SetupProgress(stage: .complete, status: .complete, nextAction: nil, notValidated: scopes)
        }
        #expect(throws: OpsError.self) {
            try SetupProgress(stage: .verification, status: .complete, nextAction: nil, checks: [passed], notValidated: scopes)
        }
        #expect(throws: OpsError.self) {
            try SetupProgress(stage: .complete, status: .ready, nextAction: .run(command: command), notValidated: scopes)
        }
    }

    @Test("configure and reports do not enter release-only setup", arguments: [SetupProgress.Goal.configure, .reports])
    func goalBoundaries(goal: SetupProgress.Goal) {
        let stages: [SetupProgress.Stage] = [.crashSymbols, .completion]
        for stage in stages {
            #expect(throws: OpsError.self) {
                try SetupProgress(goal: goal, stage: stage, status: .needsAnswer,
                    nextAction: .answer(questions: [question], command: command), notValidated: scopes)
            }
        }
    }

    @Test("questions require distinct IDs and meaningful unique options")
    func malformedQuestions() {
        let sets: [[InitQuestion]] = [[], [question, question], [.init(id: "", prompt: "Choose.", options: nil)],
            [.init(id: "profile", prompt: " ", options: nil)], [.init(id: "profile", prompt: "Choose.", options: [])],
            [.init(id: "profile", prompt: "Choose.", options: ["default", "default"])]]
        for questions in sets {
            #expect(throws: OpsError.self) {
                try SetupProgress(stage: .credentials, status: .needsAnswer,
                    nextAction: .answer(questions: questions, command: command), notValidated: scopes)
            }
        }
    }

    @Test("empty actions, missing action kinds and unusable continuation argv are rejected")
    func malformedActions() {
        let actionSets: [[JSONValue]] = [[], ["instruction"], [["instruction": "Repair."]], [["kind": " "]]]
        for actions in actionSets {
            #expect(throws: OpsError.self) {
                try SetupProgress(stage: .credentials, status: .needsAction,
                    nextAction: .act(actions: actions, command: command), notValidated: scopes)
            }
        }
        for argv in [[], [" "], ["pellar", "--project", "sample\0other"]] {
            #expect(throws: OpsError.self) {
                try SetupProgress(stage: .verification, status: .ready, nextAction: .run(command: argv), notValidated: scopes)
            }
        }
        #expect(throws: OpsError.self) {
            try SetupProgress(stage: .verification, status: .blocked,
                nextAction: .blocked(reason: " ", command: nil), notValidated: scopes)
        }
    }

    @Test("duplicate checks, blank identity sources and duplicate unvalidated scopes cannot hide evidence")
    func malformedEvidence() {
        #expect(throws: OpsError.self) {
            try SetupProgress.verification(checks: [passed, passed], notValidated: scopes)
        }
        #expect(throws: OpsError.self) {
            try SetupProgress.verification(checks: [.init(id: " ", status: .pass, summary: "Checked.")], notValidated: scopes)
        }
        #expect(throws: OpsError.self) {
            try SetupProgress.verification(identity: ["teamID": .init(value: "ABCDE12345", provenance: .configured, source: "")],
                                           checks: [passed], notValidated: scopes)
        }
        #expect(throws: OpsError.self) {
            try SetupProgress.verification(checks: [passed], notValidated: ["upload", "upload"])
        }
    }
}
