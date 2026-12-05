import Foundation
import PellarCore

enum InitSetupFlow {
    static let notValidated = ["archive_export", "upload", "submit", "release", "signing_permissions", "mutation_permissions"]

    static func command(goal: SetupProgress.Goal, project: String?, checkout: String?, app: String?,
                        profile: String?, registryDirectory: String?, noProbe: Bool, keys: [String] = [],
                        answers: [String: String] = [:]) -> [String] {
        var result = ["pellar", "init", "--goal", goal.rawValue]
        if let project { result += ["--project", project] }
        if let checkout { result += ["--checkout", checkout] }
        if let app { result += ["--app", app] }
        if let profile { result += ["--profile", profile] }
        if let registryDirectory { result += ["--registry-directory", registryDirectory] }
        for key in keys { result += ["--key", key] }
        for id in answers.keys.sorted() { result += ["--answer", id + "=" + answers[id]!] }
        if noProbe { result.append("--no-probe") }
        return result + ["--json", "--non-interactive"]
    }

    static func configureCommand(goal: SetupProgress.Goal, project: String, directory: String,
                                 checkout: String?, profile: String?, section: String,
                                 online: Bool, write: Bool) -> [String] {
        var result = projectCommand(goal: goal, section: section, context: ["--project", project, "--registry-directory", directory])
        if let checkout { result += ["--checkout", checkout] }
        if let profile { result += ["--profile", profile] }
        if online { result.append("--online") }
        if write { result.append("--write") }
        return result + ["--json", "--non-interactive"]
    }

    static func projectCommand(goal: SetupProgress.Goal, section: String, context: [String]) -> [String] {
        ["pellar", "projects", "configure", "--section", section, "--goal", goal.rawValue] + context
    }

    static func verification(goal: SetupProgress.Goal, project: String?, app: String?, profile: String?,
                             registryDirectory: String? = nil, noProbe: Bool, identity: [String: SetupProgress.Identity],
                             checks: [SetupProgress.Check]) throws -> SetupProgress {
        let scopes = notValidated + (goal == .reports ? ["analytics_report_request_creation"] : [])
        var command = ["pellar", "doctor", "--goal", goal.rawValue]
        if let project { command += ["--project", project] }
        if let registryDirectory { command += ["--registry-directory", registryDirectory] }
        if let app, goal == .reports { command += ["--app", app] }
        if let profile { command += ["--profile", profile] }
        if noProbe { command.append("--no-probe") }
        command += ["--json", "--non-interactive"]
        return try .init(goal: goal, stage: .verification, status: .ready, nextAction: .run(command: command),
                         identity: identity, checks: checks, notValidated: scopes + ["goal_verification"] + (noProbe ? ["online_verification"] : []))
    }

    static func human(_ progress: SetupProgress) -> [String] {
        var lines = ["Setup \(progress.goal.rawValue): \(progress.stage.rawValue) / \(progress.status.rawValue)"]
        lines += progress.identity.keys.sorted().map {
            let fact = progress.identity[$0]!
            return "\($0): \(fact.value) (\(fact.provenance.rawValue); \(fact.source))"
        }
        lines += progress.checks.map { "[\($0.status.rawValue)] \($0.id): \($0.summary)" }
        switch progress.nextAction {
        case .answer(let questions, let command):
            lines += questions.map { "question \($0.id): \($0.prompt)" + ($0.options.map { " [\($0.joined(separator: "|"))]" } ?? "") }
            lines.append("Continue with answers: " + argv(command))
        case .act(let actions, let command):
            for case .object(let fields) in actions {
                for key in ["kind", "service", "account", "requiredScope", "url", "instruction"] {
                    if case .string(let value)? = fields[key] { lines.append("action \(key): \(value)") }
                }
            }
            lines.append("After completing the actions: " + argv(command))
        case .run(let command):
            lines.append("Next read/local step: " + argv(command))
        case .blocked(let reason, let command):
            lines.append("Stopped: " + reason)
            if let command { lines.append("After the blocking condition changes: " + argv(command)) }
        case nil:
            break
        }
        if !progress.notValidated.isEmpty { lines.append("Not validated: " + progress.notValidated.joined(separator: ", ")) }
        return lines
    }

    static func argv(_ command: [String]) -> String {
        command.map { value in
            if value.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "-._/:=".contains($0)) }) { return value }
            return "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
        }.joined(separator: " ")
    }
}
