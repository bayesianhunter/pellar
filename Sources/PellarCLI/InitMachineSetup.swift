import Foundation
import Darwin
import PellarASC
import PellarCore

enum InitMachineSetup {
    static let appLookupCredential = "app_lookup_credential"
    static let symbolAnswers: Set<String> = ["crash_symbols", "sentry_organization", "sentry_project", "sentry_region", "sentry_sdk", "sentry_symbol_upload"]
    static let completionAnswers: Set<String> = ["github_release", "github_prerelease", "permission", "outside_pellar", "notes_file",
                                                  "tag_scheme", "release_branches", "tag_prefix", "tag_counter_separator"]

    static func isCredentialAnswer(_ id: String) -> Bool {
        id == "default_profile" || id == "key_path" || id.hasPrefix("key_") || id.hasPrefix("issuer_")
            || id.hasPrefix("name_") || id.hasPrefix("route_")
    }

    static func answers(_ items: [String]) throws -> [String: String] {
        var result: [String: String] = [:]
        for item in items {
            guard let separator = item.firstIndex(of: "="), separator != item.startIndex else {
                throw OpsError(code: .usageError, message: "--answer takes <id>=<value>.")
            }
            let id = String(item[..<separator]), value = String(item[item.index(after: separator)...])
            guard isCredentialAnswer(id) || symbolAnswers.contains(id) || completionAnswers.contains(id)
                    || ["project", "checkout", "app", "xcode_candidate", appLookupCredential].contains(id) || id.hasPrefix("project_route_") else {
                throw OpsError(code: .usageError, message: "Unknown setup answer; never pass a token, password or DSN.")
            }
            guard result[id] == nil || result[id] == value else {
                throw OpsError(code: .usageError, message: "Conflicting answers for the same setup question.")
            }
            if id.hasPrefix("name_") { try ProfileName.require(value) }
            result[id] = value
        }
        return result
    }

    static func requireAppID(_ app: String?) throws {
        guard let app else { return }
        guard !app.isEmpty, app.allSatisfy({ $0.isASCII && $0.isNumber }) else {
            throw OpsError(code: .usageError, message: "App Store Connect app ID must contain only ASCII digits.")
        }
    }

    static func selection(_ flag: String?, answer: String?, name: String) throws -> String? {
        guard flag == nil || answer == nil || flag == answer else {
            throw OpsError(code: .usageError, message: "Conflicting --\(name) and setup answer.")
        }
        let value = flag ?? answer
        guard value == nil || value?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false else {
            throw OpsError(code: .usageError, message: "\(name) must not be empty.")
        }
        return value
    }

    static func registeredProject(_ id: String?, configuration: LocalConfiguration, directory: String?,
                                  environment: [String: String]) throws -> (project: ReleaseProjectDescriptor, directory: String)? {
        guard let id else { return nil }
        guard !id.isEmpty, id.count <= 64, id.allSatisfy({ $0.isASCII && ($0.isLowercase || $0.isNumber || $0 == "-") }) else {
            throw OpsError(code: .usageError, message: "Project IDs use lowercase letters, digits and hyphens.")
        }
        let directories = try ReleaseProjectRegistry.searchDirectories(directory, configured: configuration.registryDirectories,
                                                                       environment: environment)
        if let directory {
            // Machine bindings use the project ID alone. An earlier registry must not receive this checkout or profile.
            let preceding = configuration.registryDirectories.prefix { !SetupDoctor.sameFile($0, directory) }
            if let other = try ReleaseProjectRegistry.locate(id: id, in: Array(preceding)) {
                throw OpsError(code: .configurationError,
                    message: "Project \(id) in \(directory) would be shadowed by \(other). Choose a unique project ID or resolve the registry order before binding it.")
            }
        }
        // Init creates a new explicit directory when it saves the project.
        if let directory, try !ReleaseProjectRegistry.directoryExists(directory) { return nil }
        guard let found = try ReleaseProjectRegistry.locate(id: id, in: directories) else { return nil }
        return (try ReleaseProjectRegistry.load(id: id, from: found), found)
    }

    static func persist(_ configuration: LocalConfiguration, expected: LocalConfiguration?, path: String) throws -> Bool {
        try configuration.commit(replacing: expected, at: path)
    }

    static func bind(_ target: ReleaseProjectDescriptor, directory: String, checkout: String?, profile: String?,
                     goal: SetupProgress.Goal, answers: [String: String], configuration: inout LocalConfiguration) throws {
        let existing = configuration.projects[target.id]
        var routes = existing?.capabilityProfiles ?? [:]
        for (key, value) in answers where key.hasPrefix("project_route_") {
            guard let capability = KeyCapability(rawValue: String(key.dropFirst("project_route_".count))),
                  value == "none" || configuration.profiles[value] != nil else {
                throw OpsError(code: .usageError, message: "A project route requires a known capability and configured profile or none.")
            }
            routes[capability] = value == "none" ? nil : value
        }
        let locators = existing?.keychainLocators ?? (!goal.isRelease ? [] : ProjectDoctor.derivedLocators(target).filter {
            $0.purpose != .reviewDemoAccount || KeychainPresence.exists(service: $0.service, account: $0.account)
        })
        configuration.projects[target.id] = .init(checkout: checkout ?? existing?.checkout, profile: profile ?? existing?.profile,
                                                keychainLocators: locators, capabilityProfiles: routes)
        if !configuration.registryDirectories.contains(directory) { configuration.registryDirectories.append(directory) }
    }

    static func identity(_ target: ReleaseProjectDescriptor, directory: String) -> [String: SetupProgress.Identity] {
        let source = directory + "/" + target.id + ".json"
        var result: [String: SetupProgress.Identity] = [:]
        for (name, value) in ["project": target.id, "repository": target.repository.display, "scheme": target.xcode.scheme,
                              "configuration": target.xcode.configuration, "container": target.xcode.path,
                              "bundleIdentifier": target.expectedBundleIdentifier, "teamID": target.expectedTeamID] {
            result[name] = .init(value: value, provenance: .configured, source: source)
        }
        if let app = target.ascAppID { result["ascAppID"] = .init(value: app, provenance: .configured, source: source) }
        return result
    }

    static func continuation(_ progress: SetupProgress, command: [String], noProbe: Bool,
                             identity: [String: SetupProgress.Identity], checks: [SetupProgress.Check],
                             appLookupAfterConsent: [String]? = nil) throws -> SetupProgress {
        let next: SetupProgress.NextAction?
        var status = progress.status
        switch progress.nextAction {
        case .answer(let questions, _): next = .answer(questions: questions, command: removingAnswers(Set(questions.map(\.id)), from: command))
        case .act(let actions, _): next = .act(actions: actions, command: removingAnswers(["sentry_sdk", "sentry_symbol_upload"], from: command))
        case .blocked(let reason, _): next = .blocked(reason: reason, command: command)
        case .run where noProbe:
            status = .unknown
            if progress.notValidated.contains("asc_app_identity"), let appLookupAfterConsent {
                next = .blocked(reason: "Local credentials are configured. Saving the project requires a read-only App Store Connect lookup to match its bundle ID. Run the supplied command only after the owner allows online reads for this setup.",
                    command: appLookupAfterConsent)
            } else {
                next = .blocked(reason: "The no-probe constraint prevents the required online check.", command: command)
            }
        default: next = progress.nextAction
        }
        let ids = Set(progress.checks.map(\.id))
        return try .init(goal: progress.goal, stage: progress.stage, status: status, nextAction: next,
            identity: identity.merging(progress.identity) { _, new in new },
            checks: checks.filter { !ids.contains($0.id) } + progress.checks, notValidated: progress.notValidated)
    }

    static func sectionFinished(_ result: ProjectConfiguration.Result, section: ProjectConfiguration.Section) -> Bool {
        if result.setup.status == .complete { return true }
        guard case .run(let command) = result.setup.nextAction,
              let position = command.firstIndex(of: "--section"), position + 1 < command.count else { return false }
        return command[position + 1] != section.rawValue
    }

    static func removingAnswers(_ ids: Set<String>, from command: [String]) -> [String] {
        var result: [String] = []
        var index = 0
        while index < command.count {
            if command[index] == "--answer", index + 1 < command.count,
               ids.contains(String(command[index + 1].prefix { $0 != "=" })) {
                index += 2
            } else {
                result.append(command[index]); index += 1
            }
        }
        return result
    }
}
