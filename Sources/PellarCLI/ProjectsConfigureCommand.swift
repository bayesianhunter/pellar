import ArgumentParser
import Foundation
import PellarCore
import PellarExecution

public struct ProjectsConfigureCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "configure",
        abstract: "Preview verified project configuration and explicit policy choices; save locally with --write.")
    @OptionGroup public var global: GlobalOptions
    @OptionGroup public var credentials: ASCCredentialOptions
    @Option(name: .customLong("project"), help: "Exact project ID to create or configure.") var project: String
    @Option(name: .customLong("section"), help: "Configuration section: identity, crash-symbols, completion, tags, or release.") var section = "identity"
    @Option(name: .customLong("goal"), help: "Setup goal: configure, testflight, or app-store; policy setup requires a release goal.") var goal = "configure"
    @Option(name: .customLong("registry-directory"), help: "Absolute registry directory; otherwise use the resolved project's directory or the standard local projects directory.") var registryDirectory: String?
    @Option(name: .customLong("checkout"), help: "Absolute app Git checkout root.") var checkout: String?
    @Option(name: .long, help: "Exact App Store Connect app ID to verify against the Xcode Bundle ID in the identity section.") var app: String?
    @Option(name: .customLong("project-path"), help: "Checkout-relative Xcode project path, including nested directories.") var projectPath: String?
    @Option(name: .customLong("workspace"), help: "Checkout-relative Xcode workspace path, including nested directories.") var workspace: String?
    @Option(name: .customLong("scheme"), help: "Verified shared application scheme to select.") var scheme: String?
    @Option(name: .customLong("configuration"), help: "Verified archive configuration to select.") var buildConfiguration: String?
    @Option(name: .customLong("release-enabled"), help: "Explicit true or false project release policy; only in the release section, never a run authorization.") var releaseEnabled: Bool?
    @Option(name: .customLong("answer"), help: "Non-secret configuration answer <id>=<value> (repeatable); use returned question IDs.") var answers: [String] = []
    @Option(name: .customLong("asset"), help: "Checkout-relative completion asset path (repeatable); supports {marketingVersion} and {build}.") var assets: [String] = []
    @Flag(name: .customLong("online"), help: "Allow read-only ASC or Sentry identity/access verification; never remote writes.") var online = false
    @Flag(name: .customLong("write"), help: "Save the reviewed project configuration locally; omitted means preview only.") var write = false

    @TaskLocal static var commandRunner: any CommandRunning = SwiftSubprocessCommandRunner()

    public init() {}

    public func run() async throws {
        guard let section = ProjectConfiguration.Section(rawValue: section), let goal = SetupProgress.Goal(rawValue: goal), goal != .appleAds else {
            throw OpsError(code: .usageError, message: "Unknown configuration section or setup goal.")
        }
        var request = ProjectConfiguration.Request(projectID: project)
        request.registryDirectory = registryDirectory
        request.checkout = checkout
        request.appID = app
        try credentials.validateSetupSelectors()
        request.credentialArguments = ManagedArtifacts.credentialArguments(credentials)
        request.goal = goal
        request.section = section
        request.projectPath = projectPath
        request.workspace = workspace
        request.scheme = scheme
        request.configuration = buildConfiguration
        request.releaseEnabled = releaseEnabled
        request.assets = assets
        request.online = online
        request.write = write
        for answer in answers {
            guard let separator = answer.firstIndex(of: "="), separator != answer.startIndex else {
                throw OpsError(code: .usageError, message: "--answer requires <id>=<value>.")
            }
            let key = String(answer[..<separator]), value = String(answer[answer.index(after: separator)...])
            guard request.answers[key] == nil || request.answers[key] == value else {
                throw OpsError(code: .usageError, message: "Conflicting configuration answers.")
            }
            request.answers[key] = value
        }
        let flags = try credentials.flags(project: project)
        var result = try await ProjectConfiguration.configure(request, credentials: flags, runner: Self.commandRunner)
        if let prompt = InitCommand.interactivePrompt() {
            while case .answer(let questions, _)? = result.setup.nextAction {
                let before = request.answers
                for question in questions {
                    guard let answer = prompt(question)?.trimmingCharacters(in: .whitespaces), !answer.isEmpty else { break }
                    request.answers[question.id] = answer
                }
                guard before != request.answers else { break }
                result = try await ProjectConfiguration.configure(request, credentials: flags, runner: Self.commandRunner)
                if request.answers["sentry_sdk"] == "pending" || request.answers["sentry_symbol_upload"] == "pending" { break }
            }
        }
        var human = ["\(project): \(result.setup.status.rawValue)", result.configurationWritten ? "saved project configuration" : "configuration unchanged"]
        human += result.setup.checks.map { check in
            let evidence = (try? CanonicalJSON.data(for: JSONValue.object(check.evidence))).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
            return "check \(check.id): \(check.status.rawValue) \(evidence)"
        }
        switch result.setup.nextAction {
        case .answer(let questions, let command):
            human += questions.map { "question \($0.id): \($0.prompt)" }
            human.append("continue argv: " + command.description)
        case .act(let actions, let command):
            for action in actions {
                guard case .object(let fields) = action else { continue }
                for key in ["kind", "service", "account", "requiredScope", "url", "instruction"] {
                    if case .string(let value)? = fields[key] { human.append("action \(key): \(value)") }
                }
            }
            human.append("continue argv: " + command.description)
        case .run(let command): human.append("continue argv: " + command.description)
        case .blocked(let reason, let command):
            human.append(reason)
            if let command { human.append("continue argv: " + command.description) }
        case nil: break
        }
        human.append("Project policy grants no authorization to upload, submit, or release.")
        ASCCommandSupport.emit(subcommand: "projects configure", data: try result.data, human: human)
    }
}
