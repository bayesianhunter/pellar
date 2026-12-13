import ArgumentParser
import PellarASC
import PellarCore
import PellarExecution
import Darwin
import Foundation

public struct InitCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "init",
        abstract: "Configure machine credentials and the selected goal without remote writes.",
        discussion: """
          Discover or reuse App Store Connect profiles and save confirmed machine configuration. \
          Answer unresolved choices with --answer <id>=<value> and follow setup.nextAction. \
          Project creation and edits use the same service as projects configure. Confirmed \
          credentials remain saved when project selection needs an answer. configure records \
          identity without enabling release or choosing crash-symbol/completion policy; \
          testflight and app-store retain their required choices. reports can use --app \
          without an Xcode registry. --no-probe preserves offline operation and leaves \
          online verification unresolved. Use apple-ads independently at any time to add an Ads profile. \
          Setup grants no upload, submission or release authority.
          """)

    @OptionGroup public var global: GlobalOptions
    @Option(name: .long, help: "Setup goal: configure, testflight, app-store, reports, or apple-ads.") var goal = "configure"
    @Option(name: .long, help: "Exact project ID to configure or reuse.") var project: String?
    @Option(name: .long, help: "Absolute path to the project's git checkout.") var checkout: String?
    @Option(name: .long, help: "Exact App Store Connect app ID for project verification or reports setup.") var app: String?
    @Option(name: .customLong("registry-directory"), help: "Explicit absolute project-registry directory.") var registryDirectory: String?
    @Option(name: .long, help: "Credential profile name to use for this goal.") var profile: String?
    @Option(name: .long, help: "Absolute path to a downloaded AuthKey_<KEYID>.p8 or ApiKey_<KEYID>.p8 to add (repeatable).") var key: [String] = []
    @Option(name: .long, help: "Non-secret answer from setup.nextAction: <id>=<value> (repeatable).") var answer: [String] = []
    @Flag(name: .customLong("no-probe"), help: "Do not contact App Store Connect or Sentry; leave online verification unresolved.") var noProbe = false

    @Option(name: .long, help: "Existing Apple Ads directory to import by reference with --goal apple-ads.")
    var adsDirectory: String?
    @Flag(name: .customLong("import-ads-clipboard"), help: "With explicit owner approval, read the copied Apple Ads identifier block once for the selected profile.")
    var importAdsClipboard = false

    @TaskLocal static var prompt: (@Sendable (InitQuestion) -> String?)?
    @TaskLocal static var commandRunner: any CommandRunning = SwiftSubprocessCommandRunner()
    public init() {}

    static func sanitized(_ value: String) -> String {
        let mapped = value.lowercased().map { $0.isASCII && ($0.isLetter || $0.isNumber) ? $0 : "-" }
        return String(mapped).split(separator: "-").joined(separator: "-")
    }

    public func run() async throws {
        guard let goal = SetupProgress.Goal(rawValue: goal) else {
            throw OpsError(code: .usageError, message: "--goal must be configure, testflight, app-store, reports, or apple-ads.")
        }
        if goal == .appleAds {
            guard project == nil, checkout == nil, app == nil, registryDirectory == nil, key.isEmpty else {
                throw OpsError(code: .usageError, message: "Apple Ads setup cannot take ASC keys, projects, checkouts or app selectors.")
            }
            try AdsOnboarding.start(command: "init", profile: profile, directory: adsDirectory,
                answers: answer, noProbe: noProbe, paste: importAdsClipboard)
            return
        }
        guard adsDirectory == nil, !importAdsClipboard else {
            throw OpsError(code: .usageError, message: "Apple Ads options require --goal apple-ads.")
        }
        var stage = SetupProgress.Stage.credentials
        var identity: [String: SetupProgress.Identity] = [:]
        var checks: [SetupProgress.Check] = []
        var machineWritten = false, projectWritten = false
        var keyFilesMoved: [JSONValue] = []
        var resume = InitSetupFlow.command(goal: goal, project: project, checkout: checkout, app: app,
            profile: profile, registryDirectory: registryDirectory, noProbe: noProbe)
        do {
            var given = try InitMachineSetup.answers(answer)
            let project = try InitMachineSetup.selection(project, answer: given.removeValue(forKey: "project"), name: "project")
            let checkout = try InitMachineSetup.selection(checkout, answer: given.removeValue(forKey: "checkout"), name: "checkout")
            var app = try InitMachineSetup.selection(app, answer: given.removeValue(forKey: "app"), name: "app")
            guard checkout == nil || project != nil else { throw OpsError(code: .usageError, message: "--checkout needs --project.") }
            let reviewedCredential = given.removeValue(forKey: InitMachineSetup.appLookupCredential)
            guard goal == .reports || app == nil || project != nil else {
                throw OpsError(code: .usageError, message: "--app requires --project outside the reports goal.")
            }
            guard reviewedCredential == nil || (project != nil && goal != .reports) else {
                throw OpsError(code: .usageError, message: "The reviewed credential applies only to project identity verification.")
            }
            guard goal != .reports || (checkout == nil && given["xcode_candidate"] == nil) else {
                throw OpsError(code: .usageError, message: "Reports setup does not configure an Xcode checkout.")
            }
            guard goal.isRelease || !given.keys.contains(where: { InitMachineSetup.symbolAnswers.contains($0) || InitMachineSetup.completionAnswers.contains($0) }) else {
                throw OpsError(code: .usageError, message: "Crash-symbol and completion choices require a release goal.")
            }
            guard project != nil || !given.keys.contains(where: { $0.hasPrefix("project_route_") || $0 == "xcode_candidate" }) else {
                throw OpsError(code: .usageError, message: "Project answers require --project.")
            }
            let environment = ASCOverrides.effectiveEnvironment
            let path = try LocalConfiguration.path(environment: environment)
            var saved = try LocalConfiguration.loadIfPresent(environment: environment)?.configuration
            guard let home = environment["HOME"], home.hasPrefix("/") else { throw OpsError(code: .configurationError, message: "HOME is not set.") }
            if project != nil { stage = .project }
            let registered = try InitMachineSetup.registeredProject(project, configuration: saved ?? .empty,
                directory: registryDirectory, environment: environment)
            if goal == .reports, app == nil { app = registered?.project.ascAppID }
            try InitMachineSetup.requireAppID(app ?? registered?.project.ascAppID)
            if let app, let expected = registered?.project.ascAppID, app != expected {
                throw OpsError(code: .configurationError, message: "--app differs from the selected project's configured ASC app.")
            }
            let needsProjectLookup = project != nil && goal != .reports && registered?.project.ascAppID == nil
            stage = .credentials
            var credentialAnswers = given.filter { InitMachineSetup.isCredentialAnswer($0.key) }
            var keySetup: KeySetup
            var explicitKeys = key
            while true {
                keySetup = KeySetup(configuration: saved ?? .empty, home: home, environment: environment,
                    explicitKeys: explicitKeys, answers: credentialAnswers, probe: !noProbe && !needsProjectLookup && reviewedCredential == nil,
                    goal: goal, selectedProfile: profile, project: project, appID: app ?? registered?.project.ascAppID)
                do {
                    try await keySetup.run()
                    keyFilesMoved += keySetup.keyFilesMoved
                } catch {
                    keyFilesMoved += keySetup.keyFilesMoved
                    throw error
                }
                guard !keySetup.questions.isEmpty, let reply = Self.interactivePrompt() else { break }
                // A move or chmod already happened; the next pass must see the files as they are now.
                let explicitMode = !explicitKeys.isEmpty || credentialAnswers["key_path"] != nil
                let carried = Self.credentialContinuation(keySetup.keyReports, answers: credentialAnswers,
                    home: home, environment: environment)
                credentialAnswers = carried.answers
                if explicitMode, !carried.paths.isEmpty { explicitKeys = carried.paths }
                var stopped = false
                for question in keySetup.questions {
                    guard let value = reply(question)?.trimmingCharacters(in: .whitespaces), !value.isEmpty else { stopped = true; break }
                    credentialAnswers[question.id] = value
                }
                if stopped { break }
            }
            var configuration = keySetup.configuration
            var replayAnswers = given.filter { !InitMachineSetup.isCredentialAnswer($0.key) }
            let credentialResume = Self.credentialContinuation(keySetup.keyReports, answers: credentialAnswers,
                home: home, environment: environment)
            func reentry(directory: String? = nil, worktree: String? = nil, includeCredentials: Bool = false,
                         offline: Bool = false) -> [String] {
                var answers = includeCredentials ? replayAnswers.merging(credentialResume.answers) { _, new in new } : replayAnswers
                if !noProbe && !offline { answers[InitMachineSetup.appLookupCredential] = reviewedCredential }
                return InitSetupFlow.command(goal: goal, project: project, checkout: worktree ?? checkout, app: app, profile: profile,
                    registryDirectory: directory ?? registered?.directory ?? registryDirectory, noProbe: noProbe || offline,
                    keys: includeCredentials ? credentialResume.paths : [], answers: answers)
            }
            resume = reentry(includeCredentials: true)
            func output(_ progress: SetupProgress, projectData: [String: JSONValue] = [:]) {
                emit(keySetup: keySetup, configuration: configuration, path: path, machineWritten: machineWritten,
                     projectWritten: projectWritten, keyFilesMoved: keyFilesMoved, projectData: projectData, setup: progress)
            }
            if !keySetup.complete {
                // Only corrections to existing profiles remain in a pending configuration.
                if configuration != saved ?? .empty {
                    machineWritten = try InitMachineSetup.persist(configuration, expected: saved, path: path)
                }
                let asked = Set(keySetup.questions.map(\.id))
                output(try .init(goal: goal, stage: .credentials, status: keySetup.cancelled ? .blocked : .needsAnswer,
                    nextAction: keySetup.cancelled ? .blocked(reason: "Credential setup was cancelled; new profiles were not saved.", command: resume)
                        : .answer(questions: keySetup.questions, command: InitMachineSetup.removingAnswers(asked, from: resume)),
                    notValidated: InitSetupFlow.notValidated))
                return
            }
            if let profile, configuration.profiles[profile] == nil { throw OpsError(code: .configurationError, message: "Unknown profile \(profile).") }
            machineWritten = try InitMachineSetup.persist(configuration, expected: saved, path: path)
            saved = configuration
            checks = [.init(id: "machine_configuration", status: .pass, summary: "Confirmed credential configuration is saved.", evidence: ["path": .string(path)])]
            if case .blocked(let reason, let rerun)? = keySetup.blocked {
                output(try .init(goal: goal, stage: .credentials, status: .blocked,
                    nextAction: .blocked(reason: reason, command: rerun ? reentry() : nil), checks: checks, notValidated: InitSetupFlow.notValidated))
                return
            }
            var capability: KeyCapability? = goal == .reports ? .analyticsReports : nil
            if goal == .reports, let exact = KeyCapability(rawValue: "apps_analyticsReportRequests_getToManyRelated"),
               configuration.projects[project ?? ""]?.capabilityProfiles[exact] != nil || configuration.capabilityProfiles[exact] != nil {
                capability = exact
            }
            if let selected = configuration.credentialProfileName(explicit: profile, project: project, capability: capability) {
                identity["profile"] = .init(value: selected, provenance: .configured, source: path)
            }
            resume = reentry()
            if goal == .reports {
                stage = .project
                if app == nil, let reply = Self.interactivePrompt() {
                    app = reply(.init(id: "app", prompt: "Exact ASC app ID for reports", options: nil))?.trimmingCharacters(in: .whitespacesAndNewlines)
                    if app?.isEmpty == true { app = nil }
                }
                guard let app else {
                    output(try .init(goal: goal, stage: .project, status: .needsAnswer,
                        nextAction: .answer(questions: [.init(id: "app", prompt: "Exact ASC app ID for reports", options: nil)], command: resume),
                        identity: identity, checks: checks, notValidated: InitSetupFlow.notValidated + ["analytics_report_request_creation"]))
                    return
                }
                try InitMachineSetup.requireAppID(app)
                if let registered {
                    try InitMachineSetup.bind(registered.project, directory: registered.directory, checkout: nil,
                        profile: profile, goal: goal, answers: given, configuration: &configuration)
                    machineWritten = try InitMachineSetup.persist(configuration, expected: saved, path: path) || machineWritten
                }
                identity["ascAppID"] = .init(value: app, provenance: registered?.project.ascAppID == app ? .configured : .discovered,
                    source: registered?.project.ascAppID == app ? "project registry" : "explicit reports app selection")
                stage = .verification
                output(try InitSetupFlow.verification(goal: goal, project: registered == nil ? nil : project, app: app,
                    profile: profile, registryDirectory: registered?.directory, noProbe: noProbe, identity: identity, checks: checks))
                return
            }
            guard let project else {
                if goal.isRelease {
                    stage = .project
                    output(try .init(goal: goal, stage: .project, status: .needsAnswer,
                        nextAction: .answer(questions: [.init(id: "project", prompt: "Exact project ID for this release goal", options: nil)], command: resume),
                        identity: identity, checks: checks, notValidated: InitSetupFlow.notValidated))
                } else {
                    stage = .verification
                    output(try InitSetupFlow.verification(goal: goal, project: nil, app: nil, profile: profile,
                        noProbe: noProbe, identity: identity, checks: checks))
                }
                return
            }
            stage = .project
            let worktree = checkout ?? configuration.projects[project]?.checkout
            if registered == nil, worktree == nil {
                output(try .init(goal: goal, stage: .project, status: .needsAnswer,
                    nextAction: .answer(questions: [.init(id: "checkout", prompt: "Absolute git checkout for the selected project", options: nil)], command: resume),
                    identity: identity, checks: checks, notValidated: InitSetupFlow.notValidated))
                return
            }
            guard let selected = try configuration.credentialProfile(explicit: profile, project: project) else {
                throw OpsError(code: .configurationError, message: "Select a configured credential profile for this project.")
            }
            identity["keyID"] = .init(value: selected.identity.keyID, provenance: .configured, source: path)
            identity["keyKind"] = .init(value: selected.identity.kind.rawValue, provenance: .configured, source: path)
            let fingerprint = try CanonicalJSON.sha256(of: [JSONValue.string(selected.name), selected.identity.json, .string(selected.privateKeyPath)])
            if reviewedCredential != nil { resume = reentry(worktree: worktree, offline: true) }
            let credentials = ASCCredentialFlags(exactProfile: selected)
            var request = ProjectConfiguration.Request(projectID: project)
            request.registryDirectory = registered?.directory ?? registryDirectory
            request.credentialFingerprint = fingerprint
            request.reviewedLookup = reviewedCredential
            request.checkout = worktree; request.credentialArguments = ["--profile", selected.name]; request.goal = goal; request.appID = app
            request.answers = given.filter { $0.key == "xcode_candidate" }; request.online = !noProbe; request.write = true
            var result: ProjectConfiguration.Result
            do {
                result = try await configure(&request, credentials: credentials)
            } catch let failure as OpsError where (needsProjectLookup || reviewedCredential != nil)
                && [.authenticationError, .authorizationError].contains(failure.code) {
                let stored = configuration.profiles[selected.name]
                let accepted = failure.code == .authorizationError
                configuration.recordIssuer(accepted ? .verified : .rejected, profile: selected.name)
                machineWritten = try InitMachineSetup.persist(configuration, expected: saved, path: path) || machineWritten
                if accepted { throw failure }
                let retry = reentry(worktree: worktree, offline: true)
                let next: SetupProgress.NextAction
                let status: SetupProgress.Status
                switch CredentialRejection(profile: selected.name, identity: selected.identity, stored: stored, configuration: configuration) {
                case .issuer(let question):
                    status = .needsAnswer
                    next = .answer(questions: [question], command: retry)
                case .blocked(let reason, let rerun):
                    status = .blocked
                    next = .blocked(reason: reason, command: rerun ? retry : nil)
                }
                output(try .init(goal: goal, stage: .credentials, status: status, nextAction: next,
                    identity: identity, checks: checks, notValidated: InitSetupFlow.notValidated))
                return
            }
            given.merge(request.answers) { _, new in new }
            replayAnswers.merge(request.answers) { _, new in new }
            projectWritten = result.configurationWritten
            resume = reentry(directory: result.registryDirectory, worktree: result.checkout ?? worktree)
            if !InitMachineSetup.sectionFinished(result, section: .identity) {
                let lookup = result.lookupFingerprint.map { binding in
                    InitSetupFlow.command(goal: goal, project: project, checkout: result.checkout ?? worktree,
                        app: app, profile: selected.name, registryDirectory: result.registryDirectory, noProbe: false,
                        answers: replayAnswers.merging([InitMachineSetup.appLookupCredential: binding]) { _, reviewed in reviewed })
                }
                output(try InitMachineSetup.continuation(result.setup, command: resume, noProbe: noProbe, identity: identity,
                    checks: checks, appLookupAfterConsent: lookup), projectData: try result.data)
                return
            }
            var target = try ReleaseProjectRegistry.load(id: project, from: [result.registryDirectory])
            if request.online, result.setup.checks.contains(where: { $0.id == "asc_app_identity" && $0.status == .pass }) {
                configuration.recordIssuer(.verified, profile: selected.name)
            }
            try InitMachineSetup.bind(target, directory: result.registryDirectory, checkout: result.checkout ?? worktree,
                profile: profile, goal: goal, answers: given, configuration: &configuration)
            machineWritten = try InitMachineSetup.persist(configuration, expected: saved, path: path) || machineWritten
            saved = configuration
            replayAnswers.removeValue(forKey: "xcode_candidate")
            resume = reentry(directory: result.registryDirectory, worktree: result.checkout ?? worktree)
            identity.merge(InitMachineSetup.identity(target, directory: result.registryDirectory)) { _, new in new }
            checks.append(.init(id: "project_binding", status: .pass, summary: "The registry and machine binding select the same project.", evidence: ["registryPath": .string(result.registryPath)]))
            if goal.isRelease {
                for section in [ProjectConfiguration.Section.crashSymbols, .completion] {
                    stage = section == .crashSymbols ? .crashSymbols : .completion
                    request.section = section; request.registryDirectory = result.registryDirectory; request.appID = nil
                    request.answers = given.filter { section == .crashSymbols ? InitMachineSetup.symbolAnswers.contains($0.key) : InitMachineSetup.completionAnswers.contains($0.key) }
                    result = try await configure(&request, credentials: credentials)
                    given.merge(request.answers) { _, new in new }
                    replayAnswers.merge(request.answers) { _, new in new }
                    projectWritten = result.configurationWritten || projectWritten
                    resume = reentry(directory: result.registryDirectory, worktree: result.checkout ?? worktree)
                    if !InitMachineSetup.sectionFinished(result, section: section) {
                        output(try InitMachineSetup.continuation(result.setup, command: resume, noProbe: noProbe, identity: identity, checks: checks), projectData: try result.data)
                        return
                    }
                    for id in section == .crashSymbols ? InitMachineSetup.symbolAnswers : InitMachineSetup.completionAnswers { replayAnswers.removeValue(forKey: id) }
                    resume = reentry(directory: result.registryDirectory, worktree: result.checkout ?? worktree)
                }
                target = try ReleaseProjectRegistry.load(id: project, from: [result.registryDirectory])
                if !target.releaseEnabled {
                    let command = InitSetupFlow.configureCommand(goal: goal, project: project, directory: result.registryDirectory,
                        checkout: result.checkout ?? worktree, profile: profile, section: "release", online: !noProbe, write: false)
                    output(try .init(goal: goal, stage: .verification, status: .blocked,
                        nextAction: .blocked(reason: "The registry retains releaseEnabled=false. The owner must explicitly review the hold; setup never lifts it.", command: command),
                        identity: identity, checks: checks + [.init(id: "release_policy", status: .blocked, summary: "The project retains its release hold.")], notValidated: InitSetupFlow.notValidated), projectData: try result.data)
                    return
                }
            }
            stage = .verification
            output(try InitSetupFlow.verification(goal: goal, project: project, app: nil, profile: profile,
                registryDirectory: result.registryDirectory, noProbe: noProbe, identity: identity, checks: checks), projectData: try result.data)
        } catch {
            if error is CancellationError { throw error }
            let failure = CommandFailure.map(error, action: "initialize setup", style: .plan)
            var details = failure.details ?? [:]
            if details["setup"] == nil {
                let progress = try SetupProgress(goal: goal, stage: stage,
                    status: [.transportError, .rateLimited].contains(failure.code) ? .unknown : .blocked,
                    nextAction: .blocked(reason: failure.message, command: resume), identity: identity, checks: checks, notValidated: InitSetupFlow.notValidated)
                details["setup"] = progress.json
            }
            details["machineConfigurationWritten"] = .bool(machineWritten)
            details["projectConfigurationWritten"] = .bool(projectWritten)
            details["keyFilesMoved"] = .array(keyFilesMoved)
            throw OpsError(code: failure.code, message: failure.message, details: details)
        }
    }

    private func configure(_ request: inout ProjectConfiguration.Request, credentials: ASCCredentialFlags) async throws -> ProjectConfiguration.Result {
        var result = try await ProjectConfiguration.configure(request, credentials: credentials, runner: Self.commandRunner)
        while true {
            guard case .answer(let questions, _) = result.setup.nextAction, let reply = Self.interactivePrompt() else { return result }
            let before = request.answers
            var stopped = false
            for question in questions {
                guard let value = reply(question)?.trimmingCharacters(in: .whitespaces), !value.isEmpty else { stopped = true; break }
                request.answers[question.id] = value
            }
            guard request.answers != before else { return result }
            result = try await ProjectConfiguration.configure(request, credentials: credentials, runner: Self.commandRunner)
            if stopped { return result }
        }
    }

    private func emit(keySetup: KeySetup, configuration: LocalConfiguration, path: String, machineWritten: Bool,
                      projectWritten: Bool, keyFilesMoved: [JSONValue], projectData: [String: JSONValue], setup: SetupProgress) {
        let profiles: [JSONValue] = configuration.profiles.keys.sorted().map { name in
            let identity = try? configuration.credentialProfile(explicit: name, project: nil)
            var metadata = CredentialPresentation.metadata(identity)
            for field in ["issuerID", "roleStatus", "permissionStatus", "configuredUsesArePermissions"] { metadata.removeValue(forKey: field) }
            metadata["name"] = .string(name); metadata["keyID"] = identity.map { .string($0.identity.keyID) } ?? .null
            metadata["default"] = .bool(configuration.defaultProfile == name)
            metadata["routes"] = .array(configuration.capabilityProfiles.filter { $0.value == name }.keys.sorted().map { .string($0.rawValue) })
            switch configuration.profiles[name]! {
            case .ascConfig(let path): metadata["kind"] = "ascConfigPath"; metadata["path"] = .string(path)
            case .inline(_, let path, _): metadata["kind"] = "inline"; metadata["path"] = .string(path)
            }
            metadata["issuerStatus"] = configuration.profiles[name]!.issuerStatus.map { .string($0.rawValue) } ?? .null
            return .object(metadata)
        }
        var fields: [String: JSONValue] = ["configPath": .string(path), "credentialStorage": CredentialPresentation.storage,
            "profiles": .array(profiles), "keys": .array(keySetup.keyReports),
            "defaultProfile": configuration.defaultProfile.map(JSONValue.string) ?? .null,
            "capabilityProfiles": .object(Dictionary(uniqueKeysWithValues: configuration.capabilityProfiles.map { ($0.key.rawValue, .string($0.value)) })),
            "profileNames": .array(keySetup.profileNames), "configurationWritten": .bool(machineWritten), "projectConfigurationWritten": .bool(projectWritten),
            "registryDirectories": .array(configuration.registryDirectories.map(JSONValue.string)),
            "notes": .array(keySetup.notes.map(JSONValue.string)), "keyFilesMoved": .array(keyFilesMoved),
            "secretsWritten": false, "setup": setup.json]
        if !projectData.isEmpty { fields["projectConfiguration"] = .object(projectData.filter { $0.key != "setup" }) }
        let moves = keyFilesMoved.compactMap { item -> String? in
            guard case .object(let move) = item, case .string(let from)? = move["from"], case .string(let to)? = move["to"] else { return nil }
            return "Moved \(from) to \(to) (0600)."
        }
        ASCCommandSupport.emit(subcommand: "init", data: fields,
            human: [machineWritten ? "Saved machine configuration at \(path) (0600)." : "Machine configuration unchanged at \(path)."] + moves + InitSetupFlow.human(setup) + keySetup.notes)
    }

    static func interactivePrompt() -> (@Sendable (InitQuestion) -> String?)? {
        if let prompt { return prompt }
        let mode = OpsContext.current.mode
        guard !mode.json, !mode.nonInteractive, isatty(STDIN_FILENO) != 0, isatty(STDERR_FILENO) != 0 else { return nil }
        return { question in
            let channels = OpsContext.current.channels
            channels.err(question.prompt)
            if let options = question.options { channels.err("  [\(options.joined(separator: "|"))] (empty to stop)") }
            return readLine()
        }
    }

    /// The `--key` paths and answers that reproduce this credential state on reentry; a
    /// completed move or chmod is already reflected in the file itself.
    static func credentialContinuation(_ reports: [JSONValue], answers: [String: String], home: String,
                                       environment: [String: String]) -> (paths: [String], answers: [String: String]) {
        let standard = Set(KeyDiscovery.directories(home: home, environment: environment).filter(\.standard).map(\.path))
        var paths: [String] = []
        var remaining = answers
        for case .object(let fields) in reports {
            guard fields["status"] != .string("ignored"),
                  case .string(let path)? = fields["path"], case .string(let keyID)? = fields["keyID"],
                  let key = KeyDiscovery.identify(path: path,
                      standard: standard.contains((path as NSString).deletingLastPathComponent)) else { continue }
            if !paths.contains(path) { paths.append(path) }
            let question = "key_" + keyID
            guard !key.exposed, let given = remaining[question], given == "move" || given == "chmod" else { continue }
            if key.stray { remaining[question] = "keep" } else { remaining.removeValue(forKey: question) }
        }
        if let given = remaining["key_path"] {
            let path = (given as NSString).expandingTildeInPath
            if paths.contains(path) || !FileManager.default.fileExists(atPath: path) { remaining.removeValue(forKey: "key_path") }
        }
        return (paths, remaining)
    }
}
