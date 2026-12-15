import Foundation
import PellarASC
import PellarCore
import PellarExecution

enum ProjectConfiguration {
    enum Section: String { case identity, crashSymbols = "crash-symbols", completion, tags, release }

    struct Request {
        var projectID: String
        var registryDirectory: String? = nil
        var checkout: String? = nil
        var credentialArguments: [String] = []
        var appID: String? = nil
        var goal: SetupProgress.Goal = .configure
        var section: Section = .identity
        var candidate: InitProjectCandidate? = nil
        var projectPath: String? = nil
        var workspace: String? = nil
        var scheme: String? = nil
        var configuration: String? = nil
        var releaseEnabled: Bool? = nil
        var answers: [String: String] = [:]
        var assets: [String] = []
        var online = false
        var write = false
        var credentialFingerprint: String?
        var reviewedLookup: String?
    }

    struct Result {
        let project: ReleaseProjectDescriptor?
        let registryDirectory: String
        let registryPath: String
        let checkout: String?
        let changes: [JSONValue]
        let configurationWritten: Bool
        let setup: SetupProgress
        var tagScheme: JSONValue? = nil
        var lookupFingerprint: String?

        var data: [String: JSONValue] {
            get throws {
                var data: [String: JSONValue] = ["projectID": .string(project?.id ?? URL(fileURLWithPath: registryPath).deletingPathExtension().lastPathComponent),
                 "project": try project.map(ReleaseProjectRegistry.json) ?? .null,
                 "registryPath": .string(registryPath), "changes": .array(changes),
                 "configurationWritten": .bool(configurationWritten), "remoteWrites": false, "setup": setup.json]
                if let tagScheme { data["tagScheme"] = tagScheme }
                return data
            }
        }
    }

    private static let notValidated = ["upload", "submit", "release", "signing_permission"]

    static func configure(_ input: Request, credentials: ASCCredentialFlags,
                          runner: any CommandRunning) async throws -> Result {
        try validate(input)
        var request = input
        request.answers = input.answers.filter { relevantAnswers(input.section).contains($0.key) }
        var notValidated = Self.notValidated
        let directory = try resolveDirectory(request)
        let path = directory + "/" + request.projectID + ".json"
        let original = try ProjectSetupStore.exists(path) ? ProjectSetupStore.read(path, forWriting: request.write) : nil
        var object = try original.map(decodeObject) ?? [:]
        let existing = try original.map { try descriptor(decodeObject($0)) }
        if let existing, existing.id != request.projectID {
            throw OpsError(code: .configurationError, message: "Project filename and ID do not match.")
        }
        if let requested = request.appID, let saved = existing?.ascAppID, requested != saved {
            throw OpsError(code: .configurationError, message: "--app differs from the selected project's configured ASC app.")
        }
        let localCheckout = try LocalConfiguration.loadIfPresent()?.configuration.projects[request.projectID]?.checkout
        let checkout: String?
        if let explicit = request.checkout { checkout = explicit }
        else if let localCheckout { checkout = localCheckout }
        else if let existing, ASCOverrides.effectiveEnvironment["PELLAR_CHECKOUTS_ROOT"] != nil {
            checkout = try ReleaseProjectRegistry.checkoutPath(nil, project: existing)
        } else { checkout = nil }
        var projectCheck = SetupProgress.Check(id: "project_configuration", status: existing == nil ? .unknown : .pass,
            summary: existing == nil ? "The new project has not been saved." : "The saved project configuration is valid.")
        var observedChecks: [SetupProgress.Check] = []
        var checks: [SetupProgress.Check] { [projectCheck] + observedChecks }
        var progress: SetupProgress?
        var detection: ReleaseTagSchemeDetector.Detection?

        if request.section == .identity {
            let hasSelection = request.reviewedLookup != nil || request.candidate != nil || request.projectPath != nil || request.workspace != nil
                || request.scheme != nil || request.configuration != nil || !request.answers.isEmpty
            if existing == nil || hasSelection {
                guard let checkout else {
                    return try result(request, directory: directory, project: existing, checkout: nil,
                        setup: .init(goal: request.goal, stage: .project, status: .blocked,
                            nextAction: .blocked(reason: "An absolute app checkout is required; pass --checkout.", command: nil),
                            checks: checks, notValidated: notValidated))
                }
                let repository = try await observeRepository(checkout: checkout, runner: runner)
                if let existing, repository != existing.repository {
                    try ReleaseProjectRegistry.requireRebindable(existing, descriptorPath: path)
                    throw OpsError(code: .configurationError, message: "Git origin differs from the configured project; identity was not overwritten.")
                }
                let selected: InitProjectCandidate?
                if let candidate = request.candidate {
                    guard matchesExplicitSelections(candidate, request),
                          request.answers["xcode_candidate"] == nil || request.answers["xcode_candidate"] == candidate.answer else {
                        throw OpsError(code: .usageError, message: "Conflicting project candidate and explicit engineering selections.")
                    }
                    selected = candidate
                } else {
                    let discovery = try await InitProjectDiscovery.scan(checkout: checkout, runner: runner)
                    let candidates = discovery.candidates.filter { matchesExplicitSelections($0, request) }
                    guard !candidates.isEmpty || discovery.candidates.isEmpty else {
                        throw OpsError(code: .configurationError,
                            message: "No verified Xcode candidate matches the given --project-path, --workspace, --scheme or --configuration; error.details.projectDiscovery.candidates lists the \(discovery.candidates.count) found.",
                            details: ["projectDiscovery": discovery.json])
                    }
                    let filtered = InitProjectDiscovery(candidates: candidates, rejected: discovery.rejected)
                    selected = try filtered.select(answer: request.answers["xcode_candidate"])
                    if selected == nil {
                        return try result(request, directory: directory, project: existing, checkout: checkout,
                            setup: .init(goal: request.goal, stage: .project, status: .needsAnswer,
                                nextAction: .answer(questions: [filtered.question], command: command(request, directory: directory,
                                    excludingAnswers: ["xcode_candidate"])),
                                identity: identity(existing), checks: checks, notValidated: notValidated))
                    }
                }
                guard let selected else { throw OpsError(code: .internalError, message: "Missing selected project candidate.") }
                if let existing {
                    try requireIdentity(selected.identity, expected: existing)
                }
                var xcode: [String: JSONValue] = if case .object(let saved)? = object["xcode"] { saved } else { [:] }
                xcode["kind"] = .string(selected.kind.rawValue)
                xcode["path"] = .string(selected.path)
                xcode["scheme"] = .string(selected.scheme)
                xcode["configuration"] = .string(selected.configuration)
                if existing == nil {
                    object = ["schemaVersion": .string(PellarSchemaVersion.v1), "id": .string(request.projectID),
                              "repository": repository.json, "sourcePolicy": "AGENTS.md", "releaseEnabled": false,
                              "expectedBundleIdentifier": .string(selected.identity.bundleIdentifier),
                              "expectedTeamID": .string(selected.identity.teamID)]
                }
                object["xcode"] = .object(xcode)
                let proposed = try descriptor(object)
                let container = try proposed.container(in: checkout)
                // A saved xcconfig remains part of the identity probe when the selected scheme changes.
                if existing?.xcode.buildOverrides != nil {
                    let observed = try await XcodeBuildIdentityProbe(runner: runner, projectDirectory: checkout,
                        container: container, scheme: proposed.xcode.scheme, configuration: proposed.xcode.configuration,
                        buildOverrides: proposed.xcode.buildOverrides).identity()
                    try requireIdentity(observed, expected: proposed)
                }
                observedChecks.append(.init(id: "xcode_identity", status: .pass,
                    summary: "Git origin and a single application build identity were observed."))
                let fingerprint = try request.credentialFingerprint.map { credential in
                    try CanonicalJSON.sha256(of: JSONValue.object(["credential": .string(credential),
                        "project": .string(request.projectID), "registry": .string(path), "checkout": .string(checkout),
                        "repository": repository.json, "target": selected.json,
                        "app": (request.appID ?? existing?.ascAppID).map(JSONValue.string) ?? .null]))
                }
                if let reviewed = request.reviewedLookup, reviewed != fingerprint {
                    throw OpsError(code: .configurationError, message: "The selected project or credential changed since the lookup was reviewed. Review the current target before continuing.")
                }
                guard request.online else {
                    observedChecks.append(.init(id: "asc_app_identity", status: .unknown,
                        summary: "App Store Connect has not confirmed this bundle ID."))
                    var preview = try result(request, directory: directory, project: existing, checkout: checkout,
                        setup: .init(goal: request.goal, stage: .verification, status: .ready,
                            nextAction: .run(command: command(request, directory: directory, online: true)),
                            identity: identity(proposed, observed: true), checks: checks,
                            notValidated: notValidated + ["asc_app_identity"]))
                    preview.lookupFingerprint = fingerprint
                    return preview
                }
                let appID = try await ReleaseIntentCommand.resolveAppID(client: ASCCommandSupport.makeClient(flags: credentials),
                    expectedBundle: proposed.expectedBundleIdentifier, explicit: request.appID ?? existing?.ascAppID)
                object["ascAppID"] = .string(appID)
                observedChecks.append(.init(id: "asc_app_identity", status: .pass, summary: "ASC app and bundle identity match."))
            } else if let checkout, let existing {
                _ = try await ReleaseProjectRegistry.verifyCheckout(project: existing, checkout: checkout, runner: runner, requireClean: false)
            }
        } else {
            guard let existing else {
                throw OpsError(code: .configurationError, message: "Configure project identity before selecting its policies.")
            }
            switch request.section {
            case .crashSymbols:
                let symbols = try await CrashSymbolsSetup.advance(object, answers: request.answers, noProbe: !request.online)
                object = symbols.object
                if symbols.checks["providerReadAccess"] == .string("not_probed_existing_configuration") {
                    notValidated.append("sentry_read_access")
                }
                observedChecks += symbols.checks.keys.sorted().filter {
                    $0 != "symbolUploadAccess" && symbols.checks[$0] != .string("not_probed_existing_configuration")
                }.map { key in
                    let value = symbols.checks[key]!
                    return .init(id: "crash_symbols_" + key, status: crashSymbolCheckStatus(value),
                          summary: "Crash-symbol setup evidence.", evidence: ["value": value])
                }
                if !symbols.complete {
                    let pendingIntegration = request.answers["sentry_sdk"] == "pending"
                        || request.answers["sentry_symbol_upload"] == "pending"
                    if !symbols.questions.isEmpty && !pendingIntegration {
                        let prompts = symbols.questions.map { question in
                            InitQuestion(id: question.id, prompt: question.prompt + symbols.actions.compactMap { action in
                                guard case .object(let fields) = action, case .string(let instruction)? = fields["instruction"] else { return nil }
                                return " " + instruction
                            }.joined(), options: question.options)
                        }
                        progress = try .init(goal: request.goal, stage: .crashSymbols, status: .needsAnswer,
                            nextAction: .answer(questions: prompts, command: command(request, directory: directory,
                                excludingAnswers: Set(prompts.map(\.id)))), identity: identity(existing),
                            checks: checks, notValidated: notValidated + ["sentry_upload"])
                    } else if !symbols.actions.isEmpty {
                        progress = try .init(goal: request.goal, stage: .crashSymbols, status: .needsAction,
                            nextAction: .act(actions: symbols.actions, command: command(request, directory: directory,
                                excludingAnswers: ["sentry_sdk", "sentry_symbol_upload"], online: true)),
                            identity: identity(existing), checks: checks, notValidated: notValidated + ["sentry_upload"])
                    }
                }
                if symbols.complete {
                    observedChecks.append(.init(id: "crash_symbols", status: .pass, summary: "The crash-symbol choice is configured; upload permission was not exercised."))
                }
            case .completion:
                detection = await detectScheme(checkout: checkout, runner: runner)
                let questions = try applyCompletion(request, repository: existing.repository, object: &object, detection: detection)
                if !questions.isEmpty {
                    progress = try .init(goal: request.goal, stage: .completion, status: .needsAnswer,
                        nextAction: .answer(questions: questions, command: command(request, directory: directory,
                            excludingAnswers: Set(questions.map(\.id)))), identity: identity(existing),
                        checks: checks, notValidated: notValidated)
                }
            case .tags:
                detection = await detectScheme(checkout: checkout, runner: runner)
                let questions = try applyTagChoice(request, object: &object, detection: detection,
                    required: storedTagPolicy(in: object) == nil, permission: nil)
                if !questions.isEmpty {
                    progress = try .init(goal: request.goal, stage: .verification, status: .needsAnswer,
                        nextAction: .answer(questions: questions, command: command(request, directory: directory,
                            excludingAnswers: Set(questions.map(\.id)))), identity: identity(existing),
                        checks: checks, notValidated: notValidated)
                }
            case .release:
                let enabled = try releaseChoice(request)
                if let enabled {
                    if enabled && !existing.releaseEnabled {
                        guard let checkout else { throw OpsError(code: .configurationError, message: "Enabling release policy requires the configured app checkout.") }
                        _ = try await ReleaseProjectRegistry.verifyCheckout(project: existing, checkout: checkout, runner: runner, requireClean: false)
                        let observed = try await XcodeBuildIdentityProbe(runner: runner, projectDirectory: checkout,
                            container: existing.container(in: checkout), scheme: existing.xcode.scheme,
                            configuration: existing.xcode.configuration, buildOverrides: existing.xcode.buildOverrides).identity()
                        try requireIdentity(observed, expected: existing)
                        guard request.online else {
                            return try result(request, directory: directory, project: existing, checkout: checkout,
                                setup: .init(goal: request.goal, stage: .verification, status: .ready,
                                    nextAction: .run(command: command(request, directory: directory, online: true)),
                                    identity: identity(existing), checks: checks, notValidated: notValidated + ["asc_app_identity"]))
                        }
                        _ = try await ReleaseIntentCommand.resolveAppID(client: ASCCommandSupport.makeClient(flags: credentials),
                            expectedBundle: existing.expectedBundleIdentifier, explicit: existing.ascAppID)
                    }
                    object["releaseEnabled"] = .bool(enabled)
                } else {
                    progress = try .init(goal: request.goal, stage: .verification, status: .needsAnswer,
                        nextAction: .answer(questions: [.init(id: "release_enabled",
                            prompt: "Allow separately authorized release execution for this project? This choice grants no run permission.",
                            options: ["false", "true"])], command: command(request, directory: directory)),
                        identity: identity(existing), checks: checks, notValidated: notValidated)
                }
            case .identity: break
            }
        }

        let project = try descriptor(object)
        let changes = differences(before: try original.map(decodeObject) ?? [:], after: object)
        var written = false
        if request.write && !changes.isEmpty {
            let bytes = try CanonicalJSON.data(for: JSONValue.object(object)) + Data([10])
            guard bytes.count <= 65_536 else { throw OpsError(code: .configurationError, message: "Project configuration exceeds the 64 KiB limit.") }
            if let original { try ProjectSetupStore.commit(bytes, replacing: original, at: path) }
            else { try ProjectSetupStore.create(bytes, at: path) }
            written = true
            projectCheck = .init(id: "project_configuration", status: .pass, summary: "The project configuration was saved.")
        }
        if progress == nil {
            if !request.write && !changes.isEmpty {
                progress = try .init(goal: request.goal, stage: .verification, status: .ready,
                    nextAction: .run(command: command(request, directory: directory, write: true)),
                    identity: identity(project), checks: checks, notValidated: notValidated)
            } else {
                var continuation = request
                continuation.checkout = checkout
                progress = try nextProgress(continuation, project: project, directory: directory, checks: checks, notValidated: notValidated)
            }
        }
        var result = Result(project: project, registryDirectory: directory, registryPath: path, checkout: checkout,
                      changes: changes, configurationWritten: written, setup: progress!)
        if request.section == .tags || request.section == .completion {
            result.tagScheme = tagSchemeSummary(project: project, detection: detection)
        }
        return result
    }

    private static func matchesExplicitSelections(_ candidate: InitProjectCandidate, _ r: Request) -> Bool {
        (r.projectPath == nil || (candidate.kind == .project && candidate.path == r.projectPath))
            && (r.workspace == nil || (candidate.kind == .workspace && candidate.path == r.workspace))
            && (r.scheme == nil || candidate.scheme == r.scheme)
            && (r.configuration == nil || candidate.configuration == r.configuration)
    }

    private static func crashSymbolCheckStatus(_ value: JSONValue) -> SetupProgress.Check.Status {
        if value == .string("blocked") || value == .string("pending") || value == .string("missing") { return .blocked }
        if value == .string("unverified") || value == .string("not_probed_existing_configuration") { return .unknown }
        return .pass
    }

    private static func validate(_ r: Request) throws {
        guard !r.projectID.isEmpty, r.projectID.allSatisfy({ $0.isASCII && ($0.isLowercase || $0.isNumber || $0 == "-") }) else {
            throw OpsError(code: .usageError, message: "Invalid --project ID.")
        }
        guard r.projectPath == nil || r.workspace == nil else { throw OpsError(code: .usageError, message: "Choose only one of --project-path and --workspace.") }
        guard r.goal != .reports else { throw OpsError(code: .usageError, message: "Reports use an explicit ASC app/profile; project configuration does not create an Xcode registry for reports.") }
        try InitMachineSetup.requireAppID(r.appID)
        let engineering = r.appID != nil || r.candidate != nil || r.projectPath != nil || r.workspace != nil || r.scheme != nil || r.configuration != nil
        guard r.section == .identity || !engineering else { throw OpsError(code: .usageError, message: "Engineering selections belong to the identity section.") }
        guard r.section == .release || r.releaseEnabled == nil else { throw OpsError(code: .usageError, message: "Release enablement is a separate release-section choice.") }
        guard r.section == .completion || r.assets.isEmpty else { throw OpsError(code: .usageError, message: "Assets belong to the completion section.") }
        if r.section == .crashSymbols || r.section == .completion {
            guard r.goal.isRelease else { throw OpsError(code: .usageError, message: "Crash-symbol and completion sections require --goal testflight or --goal app-store.") }
        }
        let allowed = Set([Section.identity, .release, .completion, .tags, .crashSymbols].flatMap { relevantAnswers($0) })
        guard Set(r.answers.keys).isSubset(of: allowed) else { throw OpsError(code: .usageError, message: "Unknown configuration answer; secrets never belong in --answer.") }
    }

    private static func relevantAnswers(_ section: Section) -> Set<String> {
        switch section {
        case .identity: return ["xcode_candidate"]
        case .release: return ["release_enabled"]
        case .completion: return Set(["github_release", "github_prerelease", "permission", "outside_pellar", "notes_file"]).union(tagAnswers)
        case .tags: return tagAnswers
        case .crashSymbols: return ["crash_symbols", "sentry_organization", "sentry_project", "sentry_region", "sentry_sdk", "sentry_symbol_upload"]
        }
    }

    private static func resolveDirectory(_ r: Request) throws -> String {
        if let directory = r.registryDirectory {
            try LocalConfiguration.requireAbsoluteNormalized(directory, "--registry-directory")
            return directory
        }
        return try ReleaseProjectRegistry.locate(id: r.projectID, in: ReleaseProjectRegistry.searchDirectories(nil))
            ?? (try LocalConfiguration.path() as NSString).deletingLastPathComponent + "/" + ReleaseProjectRegistry.defaultDirectoryName
    }

    private static func decodeObject(_ bytes: Data) throws -> [String: JSONValue] {
        guard case .object(let value) = try CanonicalJSON.value(from: bytes) else { throw OpsError(code: .configurationError, message: "Project configuration must be an object.") }
        return value
    }

    private static func descriptor(_ object: [String: JSONValue]) throws -> ReleaseProjectDescriptor {
        do {
            return try JSONDecoder().decode(ReleaseProjectDescriptor.self, from: CanonicalJSON.data(for: JSONValue.object(object))).validated()
        } catch let failure as OpsError { throw failure }
        catch { throw OpsError(code: .configurationError, message: "Project configuration has an incompatible or invalid shape.") }
    }

    private static func observeRepository(checkout: String, runner: any CommandRunning) async throws -> RepositoryIdentity {
        try LocalConfiguration.requireAbsoluteNormalized(checkout, "--checkout")
        let git = GitFacts(runner: runner, directory: checkout)
        let root = try await git.repositoryRoot()
        guard URL(fileURLWithPath: root).resolvingSymlinksInPath() == URL(fileURLWithPath: checkout).resolvingSymlinksInPath() else {
            throw OpsError(code: .configurationError, message: "--checkout must be the app git worktree root.")
        }
        return try await RepositoryObservation.read(runner: runner, directory: checkout)
    }

    private static func requireIdentity(_ observed: XcodeIdentity, expected: ReleaseProjectDescriptor) throws {
        guard observed.bundleIdentifier == expected.expectedBundleIdentifier, observed.teamID == expected.expectedTeamID else {
            throw OpsError(code: .configurationError, message: "Observed Xcode bundle/team differs from the configured project; identity was not overwritten.")
        }
    }

    private static func releaseChoice(_ r: Request) throws -> Bool? {
        guard let answer = r.answers["release_enabled"] else { return r.releaseEnabled }
        guard answer == "true" || answer == "false", r.releaseEnabled == nil || r.releaseEnabled == (answer == "true") else {
            throw OpsError(code: .usageError, message: "Choose a single release_enabled=true|false value.")
        }
        return answer == "true"
    }

    private static func applyCompletion(_ r: Request, repository: RepositoryIdentity, object: inout [String: JSONValue],
                                        detection: ReleaseTagSchemeDetector.Detection?) throws -> [InitQuestion] {
        if r.answers.isEmpty && r.assets.isEmpty, let saved = object["completion"] {
            let policy = try JSONDecoder().decode(ReleaseCompletionPolicy.self, from: CanonicalJSON.data(for: saved))
            if policy.issues(repository: repository).isEmpty { return [] }
        }
        for key in ["github_release", "github_prerelease"] {
            if let mode = r.answers[key], ReleaseCompletionPolicy.GitHubMode(rawValue: mode) == nil {
                throw OpsError(code: .usageError, message: "\(key) must be disabled, draft, or publish.")
            }
        }
        for key in ["permission", "outside_pellar"] {
            if let permission = r.answers[key], ReleaseFollowUpPolicy.Permission(rawValue: permission) == nil {
                throw OpsError(code: .usageError, message: "Completion permissions must be act or report_only.")
            }
        }
        var questions: [InitQuestion] = []
        if r.answers["github_release"] == nil {
            questions.append(.init(id: "github_release", prompt: "GitHub Release completion policy",
                options: repository.githubRepository == nil ? ["disabled"] : ["disabled", "draft", "publish"]))
        }
        if r.answers["permission"] == nil { questions.append(.init(id: "permission", prompt: "Permission for completion tags and GitHub Releases", options: ["report_only", "act"])) }
        if storedTagPolicy(in: object) == nil && r.answers["tag_scheme"] == nil { questions.append(tagSchemeQuestion(detection)) }
        if !questions.isEmpty { return questions }
        guard let mode = ReleaseCompletionPolicy.GitHubMode(rawValue: r.answers["github_release"]!),
              let permission = ReleaseFollowUpPolicy.Permission(rawValue: r.answers["permission"]!),
              r.answers["outside_pellar"] == nil || ReleaseFollowUpPolicy.Permission(rawValue: r.answers["outside_pellar"]!) != nil else {
            throw OpsError(code: .usageError, message: "Invalid completion policy or permission choice.")
        }
        let policy = ReleaseCompletionPolicy(githubRelease: mode,
            githubPrerelease: r.answers["github_prerelease"].flatMap(ReleaseCompletionPolicy.GitHubMode.init(rawValue:)) ?? .disabled,
            notesFile: r.answers["notes_file"], assets: r.assets)
        guard policy.issues(repository: repository).isEmpty else {
            throw OpsError(code: .usageError, message: policy.issues(repository: repository).joined(separator: "; "))
        }
        _ = try applyTagChoice(r, object: &object, detection: detection, required: false, permission: permission)
        object["completion"] = try CanonicalJSON.value(from: CanonicalJSON.data(for: policy))
        var follow: [String: JSONValue] = if case .object(let saved)? = object["followUp"] { saved } else { [:] }
        follow["submittedForReview"] = .string(permission.rawValue)
        follow["released"] = .string(permission.rawValue)
        if let outside = r.answers["outside_pellar"] {
            follow["releasedOutsidePellar"] = .string(outside)
            follow["submittedOutsidePellar"] = .string(outside)
        }
        object["followUp"] = .object(follow)
        return []
    }

    // MARK: Tag scheme

    private static let tagAnswers: Set<String> = ["tag_scheme", "release_branches", "tag_prefix", "tag_counter_separator"]

    private static func storedTagPolicy(in object: [String: JSONValue]) -> JSONValue? {
        guard let value = object["tags"], value != .null else { return nil }
        return value
    }

    /// One-line differences, in the order schemes add tagged events.
    static let schemeSummaries: [(ReleaseTagPolicy.Scheme, String)] = [
        (.releaseCandidate, "tag v1.2.3-rc.N when the App Store submission is observed and v1.2.3 when the version is on sale"),
        (.finalOnly, "tag only v1.2.3 when the version is on sale"),
        (.prereleaseChain, "also tag v1.2.3-beta.N when a build first reaches TestFlight testers, then rc and final"),
        (.everyBuild, "also tag builds/1.2.3/<build> when App Store Connect finishes processing each uploaded build, then rc and final"),
    ]

    static func recommendedScheme(_ detection: ReleaseTagSchemeDetector.Detection?) -> ReleaseTagPolicy.Scheme {
        guard let scheme = detection?.scheme, scheme != .custom else { return .releaseCandidate }
        return scheme
    }

    private static func tagSchemeQuestion(_ detection: ReleaseTagSchemeDetector.Detection?) -> InitQuestion {
        let recommended = recommendedScheme(detection)
        let basis = detection.flatMap { $0.evidence.isEmpty ? nil : $0 }.map { found in
            "it matches the repository's recent tags (" + found.evidence.map { "\($0.marketingVersion): \($0.kinds.joined(separator: "+"))" }.joined(separator: ", ") + ")"
        } ?? "the repository has no release tags yet"
        let differences = schemeSummaries.map { "\($0.0.rawValue): \($0.1)" }.joined(separator: "; ")
        return .init(id: "tag_scheme",
            prompt: "Release tag scheme for every future release of this project. Recommended: \(recommended.rawValue), because \(basis). \(differences). Pellar applies the choice to every release and asks again only when it is changed.",
            options: [recommended.rawValue] + ReleaseTagPolicy.Scheme.presets.map(\.rawValue).filter { $0 != recommended.rawValue })
    }

    private static func applyTagChoice(_ r: Request, object: inout [String: JSONValue],
                                       detection: ReleaseTagSchemeDetector.Detection?, required: Bool,
                                       permission: ReleaseFollowUpPolicy.Permission?) throws -> [InitQuestion] {
        let scheme = try r.answers["tag_scheme"].map { answer in
            guard let scheme = ReleaseTagPolicy.Scheme(rawValue: answer), scheme != .custom else {
                throw OpsError(code: .usageError, message: "tag_scheme must be one of \(ReleaseTagPolicy.Scheme.presets.map(\.rawValue).joined(separator: ", ")).")
            }
            return scheme
        }
        let branches = try r.answers["release_branches"].map { answer -> [String] in
            let list = answer == "none" ? [] : answer.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            guard !list.contains(where: { $0.isEmpty || ReleaseTagPolicy.branchPatternIssue($0) }) else {
                throw OpsError(code: .usageError, message: "release_branches must be none or comma-separated branch names or patterns with at most one *.")
            }
            return list
        }
        let prefix = try r.answers["tag_prefix"].map { answer -> String in
            guard answer == "v" || answer == "none" else { throw OpsError(code: .usageError, message: "tag_prefix must be v or none.") }
            return answer == "none" ? "" : "v"
        }
        let separator = try r.answers["tag_counter_separator"].map { answer -> String in
            guard answer == "dot" || answer == "none" else {
                throw OpsError(code: .usageError, message: "tag_counter_separator must be dot or none.")
            }
            return answer == "none" ? "" : "."
        }
        let saved = try storedTagPolicy(in: object).map {
            try JSONDecoder().decode(ReleaseTagPolicy.self, from: CanonicalJSON.data(for: $0))
        }
        let current = saved ?? .defaultPolicy
        let previous = Set(current.declaredMilestones)
        guard let scheme else {
            if prefix != nil || separator != nil {
                throw OpsError(code: .usageError, message: "tag_prefix and tag_counter_separator require tag_scheme.")
            }
            if let branches {
                let updated = ReleaseTagPolicy(remote: current.remote, baseBranch: current.baseBranch, releaseBranches: branches,
                    timeZone: current.timeZone, releaseNotesLocale: current.releaseNotesLocale, adoptedAt: current.adoptedAt,
                    previousNames: current.previousNames,
                    buildProcessed: current.buildProcessed, testflightDistributed: current.testflightDistributed,
                    submittedForReview: current.submittedForReview, released: current.released)
                try requireValid(updated)
                object["tags"] = try CanonicalJSON.value(from: CanonicalJSON.data(for: updated))
            }
            if branches == nil && required { return [tagSchemeQuestion(detection)] }
            if let permission {
                applyTagPermissions(to: &object, milestones: previous, permission: permission)
            }
            return []
        }
        let firstChoice = saved == nil && (object["completion"] == nil || object["completion"] == .null)
        let useNaming = firstChoice || prefix != nil || separator != nil
        let detectedNaming = detection.flatMap { $0.scheme == nil ? nil : $0.naming }
        let inferred = saved == nil && useNaming ? detectedNaming ?? current.presetNaming : current.presetNaming
        let naming = ReleaseTagPolicy.Naming(prefix: prefix ?? inferred.prefix,
                                             counterSeparator: separator ?? inferred.counterSeparator)
        let timestamp = ISO8601DateFormatter()
        timestamp.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let adoptedAt = timestamp.string(from: Date())
        let policy = current.adopting(scheme, naming: naming, releaseBranches: branches, at: adoptedAt,
                                     useNamingForExisting: useNaming)
        try requireValid(policy)
        object["tags"] = try CanonicalJSON.value(from: CanonicalJSON.data(for: policy))
        let inherited = permission ?? (try? object["followUp"].map {
            try JSONDecoder().decode(ReleaseFollowUpPolicy.self, from: CanonicalJSON.data(for: $0)).released
        }) ?? .reportOnly
        let declared = Set(policy.declaredMilestones)
        applyTagPermissions(to: &object, milestones: permission == nil ? declared.subtracting(previous) : declared,
                            permission: inherited, removed: previous.subtracting(declared))
        return []
    }

    private static func applyTagPermissions(to object: inout [String: JSONValue],
                                            milestones: Set<ReleaseAgentTask.Milestone>,
                                            permission: ReleaseFollowUpPolicy.Permission,
                                            removed: Set<ReleaseAgentTask.Milestone> = []) {
        var follow: [String: JSONValue] = if case .object(let saved)? = object["followUp"] { saved } else { [:] }
        let original = follow
        for milestone in [ReleaseAgentTask.Milestone.buildProcessed, .testflightDistributed] {
            if milestones.contains(milestone) { follow[milestone.policyKey] = .string(permission.rawValue) }
            if removed.contains(milestone) { follow.removeValue(forKey: milestone.policyKey) }
        }
        if follow != original { object["followUp"] = .object(follow) }
    }

    private static func requireValid(_ policy: ReleaseTagPolicy) throws {
        guard policy.issues.isEmpty else { throw OpsError(code: .usageError, message: policy.issues.joined(separator: "; ")) }
    }

    private static func detectScheme(checkout: String?, runner: any CommandRunning) async -> ReleaseTagSchemeDetector.Detection? {
        guard let checkout, let names = try? await GitTagFactsReader(runner: runner, directory: checkout).tagNames() else { return nil }
        return ReleaseTagSchemeDetector.detect(tagNames: names)
    }

    static func tagSchemeSummary(project: ReleaseProjectDescriptor, detection: ReleaseTagSchemeDetector.Detection?) -> JSONValue {
        let policy = project.effectiveTagPolicy
        return .object([
            "scheme": .string(policy.scheme.rawValue),
            "source": .string(project.tagPolicySource),
            "milestones": .array(policy.declaredMilestones.map { .string($0.rawValue) }),
            "releaseBranches": .array(policy.releaseBranches.map(JSONValue.string)),
            "adoptedAt": .object(policy.adoptedAt.mapValues(JSONValue.string)),
            "detected": detection.map { found in
                .object(["scheme": found.scheme.map { .string($0.rawValue) } ?? .null,
                         "prefix": .string(found.naming.prefix), "counterSeparator": .string(found.naming.counterSeparator),
                         "evidence": .array(found.evidence.map { .object(["marketingVersion": .string($0.marketingVersion),
                                                                          "kinds": .array($0.kinds.map(JSONValue.string))]) })])
            } ?? .null,
            "recommended": .string(recommendedScheme(detection).rawValue),
            "suggestion": suggestion(project: project, detection: detection).map(JSONValue.string) ?? .null,
            "schemes": .array(schemeSummaries.map { .object(["id": .string($0.0.rawValue), "summary": .string($0.1)]) }),
        ])
    }

    /// Only a project still on the unchosen default gets a suggestion, and only
    /// when its own tags show another convention. Saving any choice ends it.
    static func suggestion(project: ReleaseProjectDescriptor, detection: ReleaseTagSchemeDetector.Detection?) -> String? {
        guard project.tags == nil, let detection, let detected = detection.scheme, detected != .custom else { return nil }
        let naming = detection.naming
        guard detected != .releaseCandidate || naming != .standard else { return nil }
        let prefix = naming.prefix.isEmpty ? "none" : naming.prefix
        let separator = naming.counterSeparator.isEmpty ? "none" : "dot"
        return "The repository's recent tags follow \(detected.rawValue) (prefix \(prefix), counter separator \(separator)); "
            + "keep its convention with projects configure --project \(project.id) --section tags --answer tag_scheme=\(detected.rawValue)"
            + " --answer tag_prefix=\(prefix) --answer tag_counter_separator=\(separator) --write,"
            + " or save release_candidate with tag_prefix=v and tag_counter_separator=dot."
    }

    private static func identity(_ project: ReleaseProjectDescriptor?, observed: Bool = false) -> [String: SetupProgress.Identity] {
        guard let project else { return [:] }
        var facts: [String: SetupProgress.Identity] = [:]
        for (key, value) in ["project": project.id, "repository": project.repository.display,
                            "bundleIdentifier": project.expectedBundleIdentifier, "teamID": project.expectedTeamID] {
            facts[key] = .init(value: value, provenance: observed ? .observed : .configured,
                               source: observed ? "git_and_xcode" : "project_registry")
        }
        return facts
    }

    private static func nextProgress(_ r: Request, project: ReleaseProjectDescriptor, directory: String,
                                     checks: [SetupProgress.Check], notValidated: [String]) throws -> SetupProgress {
        var next: Section?
        if r.goal.isRelease {
            if !project.hasCrashSymbolsChoice || project.crashSymbolsSetup != nil { next = .crashSymbols }
            else if project.completion == nil || project.completion?.issues(repository: project.repository).isEmpty == false { next = .completion }
            else if !project.releaseEnabled { next = .release }
        }
        if let next {
            var continuation = Request(projectID: project.id)
            continuation.registryDirectory = directory
            continuation.checkout = r.checkout
            continuation.credentialArguments = r.credentialArguments
            continuation.section = next
            continuation.goal = r.goal
            continuation.online = r.online
            return try .init(goal: r.goal, stage: next == .crashSymbols ? .crashSymbols : next == .completion ? .completion : .verification,
                status: .ready, nextAction: .run(command: command(continuation, directory: directory)),
                identity: identity(project), checks: checks, notValidated: notValidated)
        }
        return try .verification(goal: r.goal, identity: identity(project), checks: checks, notValidated: notValidated)
    }

    private static func result(_ r: Request, directory: String, project: ReleaseProjectDescriptor?, checkout: String?,
                               setup: SetupProgress) throws -> Result {
        Result(project: project, registryDirectory: directory, registryPath: directory + "/" + r.projectID + ".json",
               checkout: checkout, changes: [], configurationWritten: false, setup: setup)
    }

    private static func differences(before: [String: JSONValue], after: [String: JSONValue]) -> [JSONValue] {
        Set(before.keys).union(after.keys).sorted().compactMap { key in
            guard before[key] != after[key] else { return nil }
            return .object(["path": .string("/" + key), "before": before[key] ?? .null, "after": after[key] ?? .null])
        }
    }

    static func command(_ r: Request, directory: String, excludingAnswers: Set<String> = [],
                        online: Bool? = nil, write: Bool? = nil) -> [String] {
        let context = ["--project", r.projectID, "--registry-directory", directory] + r.credentialArguments
        var argv = InitSetupFlow.projectCommand(goal: r.goal, section: r.section.rawValue, context: context)
        for (flag, value) in [("--checkout", r.checkout), ("--project-path", r.projectPath),
                              ("--workspace", r.workspace), ("--scheme", r.scheme), ("--configuration", r.configuration)] {
            if let value { argv += [flag, value] }
        }
        if let app = r.appID { argv += ["--app", app] }
        if let enabled = r.releaseEnabled { argv += ["--release-enabled", String(enabled)] }
        var answers = r.answers
        if let candidate = r.candidate { answers["xcode_candidate"] = candidate.answer }
        for key in answers.keys.sorted() where !excludingAnswers.contains(key) { argv += ["--answer", key + "=" + answers[key]!] }
        for asset in r.assets { argv += ["--asset", asset] }
        if online ?? r.online { argv.append("--online") }
        if write ?? r.write { argv.append("--write") }
        return argv + GlobalOptions.continuationArguments
    }
}
