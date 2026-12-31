import ArgumentParser
import PellarASC
import PellarCore
import PellarExecution
import CryptoKit
import Darwin
import Foundation

public struct OfficialAPIPlanCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "plan", abstract: "Seal and preview one official mutation; a plan is never consent.",
        subcommands: [OfficialAPIPlanCreateCommand.self, ProtectedAPIPlanPrepareCommand.self, OfficialAPIPlanShowCommand.self, OfficialAPIAuthorizationTemplateCommand.self])
    @OptionGroup public var global: GlobalOptions
    public init() {}
}
public struct OfficialAPIPlanCreateCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "create", abstract: "Validate and seal a mutation against exact credential identifiers without opening a signing key or calling App Store Connect.")
    @OptionGroup public var global: GlobalOptions
    @Option(name: .long, help: "Project whose configured capability routes apply.") public var project: String?
    @OptionGroup public var credentials: ASCCredentialOptions
    @Option(name: .customLong("input"), help: "Private operation input, or - for bounded non-terminal stdin; values are not echoed.") public var input: String
    @Option(name: .customLong("output"), help: "Optional sealed plan path; otherwise use private storage keyed by the full plan hash.") public var output: String?
    @Option(name: .customLong("leaderboard-id"), help: "Leaderboard within the exact parent set for a Game Center member localization.") public var leaderboardID: String?
    @Option(name: .customLong("parent-id"), help: "Original parent for a child without its own GET. Seal and check membership before modifying or deleting it.") public var parentID: String?
    @Option(name: .customLong("runtime-bindings"), help: "Private JSON array of Keychain locators; values are loaded only during an authorized apply.") public var bindingsPath: String?
    public init() {}
    public func run() throws {
        let catalog = try OfficialAPICatalog.bundled(), builder = try catalog.requestBuilder()
        let value = try OfficialAPIInputFile.read(input)
        // Schema validation precedes even public identifier/configuration discovery.
        _ = try builder.prepare(value)
        let identity = try ASCCredentialsResolver.identity(flags: credentials.flags(project: project, capability: KeyCapability(rawValue: value.operationID)))
        let bindings = try bindingsPath.map { try APIMutationFiles.readBindings(at: URL(fileURLWithPath: $0)) } ?? []
        let readback = try APIMutationReadback.resolve(value, catalog: catalog, parentID: parentID, leaderboardID: leaderboardID)
        let plan = try APIMutationPlan.create(input: value, account: identity, routingProject: project, runtimeBindings: bindings, at: Date(), builder: builder, readback: readback)
        let location = try ManagedArtifacts.publishPlan(plan, lane: .api, planHash: plan.planHash, output: output,
            context: ManagedArtifacts.contextArguments(credentials: credentials, project: project))
        let route = try OfficialAPIMutationPolicy.route(input: value, catalog: catalog)
        ASCCommandSupport.emit(subcommand: "api plan create", data: ["artifacts": location.json,
            "nextAction": ManagedArtifacts.next(ManagedArtifacts.command(lane: .api, group: "plan", verb: "show", location: location)),
            "executionRoute": try JSONValue.fromEncodable(route), "networkRequests": .bool(OfficialAPIOverrides.downloaded),
            "officialSpecification": catalog.specificationStatus(), "privateKeyAccess": false, "authorized": false],
            human: ["Sealed API mutation \(plan.planHash); route: \(route.kind). Review api plan show before authorization."])
    }
}
public struct OfficialAPIPlanShowCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "show", abstract: "Show exact operation, target, payload and runtime locators before confirmation.")
    @OptionGroup public var global: GlobalOptions
    @OptionGroup public var selection: ManagedArtifactOptions
    @OptionGroup public var credentials: ASCCredentialOptions
    @Option(name: .customLong("project"), help: "Original routing project carried into the exact continuation.") public var project: String?
    @Option(name: .customLong("registry-directory"), help: "Original protected registry carried into the exact continuation.") public var registryDirectory: String?
    public init() {}
    public func run() throws {
        let catalog = try OfficialAPICatalog.bundled()
        let location = try selection.resolve(lane: .api, context: ManagedArtifacts.contextArguments(credentials: credentials, project: project, registryDirectory: registryDirectory))
        let plan = try APIMutationFiles.readPlan(at: URL(fileURLWithPath: location.planPath), builder: catalog.requestBuilder())
        let route = try OfficialAPIMutationPolicy.route(plan: plan, catalog: catalog)
        ASCCommandSupport.emit(subcommand: "api plan show", data: ["plan": try JSONValue.fromEncodable(plan), "artifacts": location.json,
            "nextAction": try ManagedArtifacts.inspect(location)["nextAction"] ?? .null,
            "executionRoute": try JSONValue.fromEncodable(route), "requiresDirectConfirmation": true, "remoteWrites": false],
            human: [try CanonicalJSON.string(for: plan), "Execution route: \(route.kind). \(route.reason)"])
    }
}
public struct OfficialAPIAuthorizationTemplateCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "authorization-template", abstract: "Derive exact plan/run placeholders for externally recorded consent; never generates consent.")
    @OptionGroup public var global: GlobalOptions
    @OptionGroup public var options: OfficialAPIRunOptions
    public init() {}
    public func run() throws {
        let (plan, store, _, location) = try options.load(), journal = try store.load(plan: plan)
        guard journal.status == "awaiting_authorization" else { throw OfficialAPIRunOptions.noReplay(location) }
        ASCCommandSupport.emit(subcommand: "api plan authorization-template", data: ["requiresDirectConfirmation": true, "artifacts": location.json,
            "nextAction": .object(["kind": "blocked", "reason": "Record direct scoped confirmation before supplying an exact grant; the template is not authorization."]),
            "plan": try JSONValue.fromEncodable(plan), "maximumGrantDurationSeconds": .int(7 * 24 * 3600),
            "authorization": ["schemaVersion": .string(PellarSchemaVersion.v1), "planHash": .string(plan.planHash), "runID": .string(journal.runID),
                "authorizationID": .string(UUID().uuidString.lowercased()), "confirmationText": .null, "authorizedAt": .null, "expiresAt": .null]],
            human: ["Exact API authorization template; fill only after direct scoped confirmation."])
    }
}
public struct OfficialAPIRunCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "run", abstract: "Single-dispatch API journals; an intent is never replayed.",
        subcommands: [OfficialAPIRunStartCommand.self, OfficialAPIRunStatusCommand.self, OfficialAPIRunApplyCommand.self, OfficialAPIRunObserveCommand.self, OfficialAPIRunCancelCommand.self])
    @OptionGroup public var global: GlobalOptions
    public init() {}
}
public struct OfficialAPIRunOptions: ParsableArguments {
    @OptionGroup public var selection: ManagedArtifactOptions
    @OptionGroup public var credentials: ASCCredentialOptions
    @Option(name: .customLong("project"), help: "Original project binding; must agree with the sealed plan.") public var project: String?
    @Option(name: .customLong("registry-directory"), help: "Original registry for protected preparation and read-back.") public var registryDirectory: String?
    public init() {}
    /// `localRecordOnly` is for commands that only read or pre-intent cancel the local journal.
    func load(localRecordOnly: Bool = false) throws -> (APIMutationPlan, APIMutationJournalStore, OfficialAPICatalog, ManagedArtifacts.Location) {
        let catalog = try OfficialAPICatalog.bundled()
        let builder = localRecordOnly ? try catalog.localRecordBuilder() : try catalog.requestBuilder()
        let location = try selection.resolve(lane: .api, context: ManagedArtifacts.contextArguments(credentials: credentials, project: project, registryDirectory: registryDirectory))
        let plan = try APIMutationFiles.readPlan(at: URL(fileURLWithPath: location.planPath), builder: builder, localRecordOnly: localRecordOnly)
        if let project, project != (plan.draft.policyContext?.projectID ?? plan.draft.routingProject) {
            throw OpsError(code: .configurationError, message: "The continuation project differs from the sealed plan.")
        }
        return (plan, APIMutationJournalStore(url: URL(fileURLWithPath: location.journalPath), builder: builder, localRecordOnly: localRecordOnly), catalog, location)
    }
    static func enrollmentRecovery(_ verb: String, _ location: ManagedArtifacts.Location, reason: String) -> JSONValue {
        let argv = ["pellar", "api", "run", verb, "--plan", location.planPath, "--journal", location.journalPath] + location.context
        return ["kind": "blocked", "reason": .string(reason), "command": .array(argv.map(JSONValue.string))]
    }
    static func emit(_ journal: APIMutationJournal, command: String, location initial: ManagedArtifacts.Location,
                     observedPlan: APIMutationPlan? = nil, trialReceipt: DefaultTrialReceipt? = nil, extra: [String: JSONValue] = [:]) throws {
        var location = initial
        location.runID = journal.runID
        let projection = try ManagedArtifacts.inspect(location, trialReceipt: trialReceipt)
        var data: [String: JSONValue] = ["runID": .string(journal.runID), "journalHead": .string(journal.head),
            "status": .string(journal.status), "automaticReplayAllowed": false,
            "meaning": "http_succeeded means one HTTP 2xx response, not business completion, review approval or release.",
            "artifacts": location.json, "nextAction": projection["nextAction"] ?? .null,
            "continuations": projection["continuations"] ?? .object([:])]
        if journal.status == "http_rejected" { data["httpStatus"] = journal.events.last?.evidence["http_status"] }
        if let id = journal.createdResourceID {
            let offer = journal.httpSuccess?.evidence["offer_resource_id"] != nil
            data[offer ? "createdOfferResourceID" : "createdResourceID"] = .string(id)
        }
        data.merge(extra) { _, new in new }
        var human = ["API run \(journal.runID): \(journal.status)."]
        if case .protectedOperation(let context)? = observedPlan?.draft.policyContext, context.isInternalEnrollment,
           case .object(let facts)? = extra["businessObservation"] {
            if case .string(let reason)? = facts["reason"] {
                let message = reason + " Check membership before observing again. Do not resend the invitation."
                human.append(message)
                if case .object(let next)? = data["nextAction"], next["kind"] == "run" {
                    data["nextAction"] = enrollmentRecovery("observe", location, reason: message)
                }
            } else if facts["state"] == "matched" && journal.status == "unknown" {
                let message = "Membership matches. The write outcome is unknown. Stop observing and do not resend the invitation."
                human.append(message)
                data["nextAction"] = ["kind": "blocked", "reason": .string(message)]
            }
        } else if observedPlan?.supportsAPIObservation == true,
           case .object(let facts)? = extra["businessObservation"] {
            if facts["state"] == "matched" && journal.status == "unknown" {
                let message = "The observed state matches. The write outcome remains unknown. Do not repeat the write."
                human.append(message)
                data["nextAction"] = ["kind": "blocked", "reason": .string(message)]
            } else if case .string(let reason)? = facts["reason"] {
                human.append(reason)
                if case .int(let status)? = facts["httpStatus"], [401, 403, 429].contains(status) {
                    data["nextAction"] = ["kind": "blocked", "reason": .string(reason)]
                }
            } else {
                human.append(facts["state"] == "matched" ? "Observed state matches." : "State unverified. Recheck with api run observe without resending.")
            }
        }
        ASCCommandSupport.emit(subcommand: "api run " + command, data: data, human: human)
    }
    static func noReplay(_ location: ManagedArtifacts.Location) -> OpsError {
        let next = (try? ManagedArtifacts.inspect(location)["nextAction"])
            ?? .object(["kind": "blocked", "reason": "Inspect this exact run; its intent must not be replayed."])
        return .init(code: .interactionRequired, message: "This API run has already dispatched or ended. Observe its outcome; never replay its intent.",
            details: ["artifacts": location.json, "nextAction": next])
    }
}
public struct OfficialAPIRunStartCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "start", abstract: "Create a private journal for an allowed generic mutation using the pinned schema, without opening credentials.")
    @OptionGroup public var global: GlobalOptions
    @OptionGroup public var options: OfficialAPIRunOptions
    public init() {}
    public func run() throws {
        let (plan, store, catalog, location) = try options.load()
        try OfficialAPIMutationPolicy.requireJournalStart(plan: plan, catalog: catalog)
        try AssetLibraryFiles.prepareDirectory(store.url.deletingLastPathComponent())
        try OfficialAPIRunOptions.emit(try store.start(plan: plan, at: Date()), command: "start", location: location)
    }
}
enum ProductCreationResponse {
    static func readPrivate(_ path: String, journal: APIMutationJournal) throws -> Data {
        guard let receipt = journal.httpSuccess?.evidence,
              case .int(let count)? = receipt["response_bytes"], path.hasPrefix("/"),
              let bytes = try SecureLocalFile.readBoundedRegularFileIfPresent(at: path,
                maximumBytes: max(1, min(count, 128 * 1024 * 1024)), requiresPrivateOwnership: true, subject: "API response"),
              bytes.count == count, receipt["response_sha256"] == .string(SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()) else {
            throw OpsError(code: .configurationError, message: "The private response does not match this run's HTTP receipt.")
        }
        return bytes
    }
}

public struct OfficialAPIRunStatusCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "status", abstract: "Read only the local exact API journal.")
    @OptionGroup public var global: GlobalOptions
    @OptionGroup public var options: OfficialAPIRunOptions
    @Option(name: .long, help: "Verify a private response file against this run's recorded HTTP size and SHA-256 without network access.") public var response: String?
    public init() {}
    public func run() throws {
        let (plan, store, catalog, location) = try options.load(localRecordOnly: true)
        let journal = try store.load(plan: plan)
        var facts: [String: JSONValue] = ["businessReadbackVerified": .bool(journal.businessReadbackVerified)]
        if let response {
            let bytes = try ProductCreationResponse.readPrivate(response, journal: journal)
            facts["responseVerified"] = true
            if case .int(let status)? = journal.httpSuccess?.evidence["http_status"], let builder = try? catalog.requestBuilder() {
                facts.merge(builder.responseValidation(body: bytes, operationID: plan.draft.input.operationID, statusCode: status, contentType: "application/json").json) { $1 }
            }
        }
        try OfficialAPIRunOptions.emit(journal, command: "status", location: location, extra: facts)
    }
}
public struct OfficialAPIRunObserveCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "observe", abstract: "Read back a supported mutation result using its original plan and signer.")
    @OptionGroup public var global: GlobalOptions
    @OptionGroup public var options: OfficialAPIRunOptions
    @Option(name: .long, help: "Verify the original private 201 receipt to match a free trial whose start date Apple selected.") public var response: String?
    public init() {}
    public func run() async throws {
        let credentials = options.credentials
        let (plan, store, catalog, location) = try options.load()
        let journal = try store.load(plan: plan)
        if journal.status == "http_rejected" {
            throw OpsError(code: .interactionRequired, message: "App Store Connect refused this write. Check api run status or read current state separately.")
        }
        guard plan.supportsAPIObservation, journal.intent != nil else {
            throw OpsError(code: .usageError, message: "Observation needs a dispatched plan with a supported business readback.")
        }
        let defaultTrial: DefaultTrialReceipt?
        if let response {
            let bytes = try ProductCreationResponse.readPrivate(response, journal: journal)
            guard try catalog.requestBuilder().responseValidation(body: bytes, operationID: plan.draft.input.operationID,
                      statusCode: 201, contentType: "application/json").passed,
                  let receipt = DefaultTrialReceipt(plan: plan, journal: journal, bytes: bytes) else {
                throw OpsError(code: .configurationError, message: "Observe with --response requires the matching 201 free trial receipt with an Apple-selected start date.")
            }
            defaultTrial = receipt
        } else {
            defaultTrial = nil
        }
        let flags = try credentials.flags(project: plan.draft.policyContext?.projectID ?? plan.draft.routingProject, capability: KeyCapability(rawValue: plan.draft.input.operationID))
        let identity = try ASCCredentialsResolver.identity(flags: flags)
        guard identity == plan.draft.account else { throw OpsError(code: .authorizationError, message: "Use the original identity recorded in the plan.") }
        let transport: any ASCTransporting
        if let override = ASCOverrides.transport { transport = override }
        else {
            let resolved = try ASCCredentialsResolver.resolve(flags: flags)
            guard resolved.identity == identity else {
                throw OpsError(code: .authorizationError, message: "Public identifiers changed while resolving the signing transport.")
            }
            transport = URLSessionASCTransport(tokenProvider: ASCTokenProvider(credentials: resolved))
        }
        let facts = try await OfficialMutationObservation.read(plan: plan, identity: identity, transport: transport, catalog: catalog,
            createdID: journal.createdResourceID, defaultTrial: defaultTrial)
        let observed = try store.recordObservation(plan: plan, journal: journal, facts: facts, at: Date())
        var artifacts = location
        artifacts.outputPath = response
        try OfficialAPIRunOptions.emit(observed, command: "observe", location: artifacts, observedPlan: plan, trialReceipt: defaultTrial, extra: ["businessObservation": .object(facts)])
    }
}
public struct OfficialAPIRunCancelCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "cancel", abstract: "Cancel before intent only; unknown writes cannot be hidden by cancellation.")
    @OptionGroup public var global: GlobalOptions
    @OptionGroup public var options: OfficialAPIRunOptions
    public init() {}
    public func run() throws {
        let (plan, store, _, location) = try options.load(localRecordOnly: true), journal = try store.load(plan: plan)
        try OfficialAPIRunOptions.emit(try store.cancel(plan: plan, expectedHead: journal.head, at: Date()), command: "cancel", location: location)
    }
}

/// Tests replace only the human prompt, never the non-interactive guard.
enum APITerminalConfirmation {
    @TaskLocal static var prompt: (@Sendable (_ preview: String, _ phrase: String) throws -> String)?
    static func confirm(plan: APIMutationPlan, runID: String) throws -> APIMutationAuthorization {
        guard !OpsContext.current.mode.nonInteractive else {
            throw OpsError(code: .interactionRequired, message: "Terminal confirmation is unavailable in non-interactive mode; provide the external exact authorization artifact.")
        }
        let phrase = "APPLY \(plan.planHash) \(runID)"
        let prepared = try OfficialAPICatalog.bundled().requestBuilder().prepare(plan.draft.input)
        let target = prepared.percentEncodedPath + (prepared.percentEncodedQuery.map { "?" + $0 } ?? "")
        let effect: String
        if let context = plan.draft.policyContext { effect = context.effectDescription + "\n" }
        else { effect = "" }
        let preview = effect + prepared.method + " " + target + "\n" + (try CanonicalJSON.string(for: plan))
        let answer: String
        if let prompt { answer = try prompt(preview, phrase) }
        else {
            guard isatty(STDIN_FILENO) != 0, isatty(STDERR_FILENO) != 0 else {
                throw OpsError(code: .interactionRequired, message: "Terminal confirmation requires interactive stdin/stderr; piped input cannot create consent.")
            }
            OpsContext.current.channels.err(preview)
            OpsContext.current.channels.err("Review the exact API effect and runtime locators. Type \(phrase) to authorize one dispatch:")
            answer = readLine() ?? ""
        }
        guard answer == phrase else { throw OpsError(code: .interactionRequired, message: "Exact terminal confirmation was not given; nothing was authorized.") }
        let now = Date(), formatter = ISO8601DateFormatter()
        return .init(planHash: plan.planHash, runID: runID, authorizationID: UUID().uuidString.lowercased(),
            confirmationText: phrase, authorizedAt: formatter.string(from: now), expiresAt: formatter.string(from: now.addingTimeInterval(15 * 60)))
    }
}
public struct OfficialAPIRunApplyCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "apply", abstract: "Apply once using an external exact authorization or an explicit interactive terminal confirmation.")
    @OptionGroup public var global: GlobalOptions
    @OptionGroup public var options: OfficialAPIRunOptions
    @Option(name: .customLong("authorization"), help: "Private run-bound grant recording direct owner consent; exclusive with --confirm.") public var authorizationPath: String?
    @Flag(name: .customLong("confirm"), help: "Preview and type the exact plan/run phrase in an interactive terminal.") public var confirm = false
    @Option(name: .customLong("authorization-output"), help: "New private artifact for terminal consent; defaults next to the journal.") public var authorizationOutput: String?
    @Option(name: .customLong("output"), help: "Save the full response at a new private path. Required for a free trial with an Apple-selected start date. Responses may contain sensitive details.") public var output: String?
    public init() {}
    public func run() async throws {
        let credentials = options.credentials
        let registryDirectory = options.registryDirectory
        guard (authorizationPath != nil) != confirm, confirm || authorizationOutput == nil else {
            throw OpsError(code: .usageError, message: "Use exactly one of --authorization or --confirm; --authorization-output belongs to terminal confirmation only.")
        }
        let (plan, store, catalog, location) = try options.load()
        try OfficialAPIMutationPolicy.requireJournalStart(plan: plan, catalog: catalog)
        guard plan.draft.policyContext != nil || registryDirectory == nil else {
            throw OpsError(code: .usageError, message: "--registry-directory is only used by protected execution.")
        }
        let prior = try store.load(plan: plan)
        guard prior.status == "awaiting_authorization" else { throw OfficialAPIRunOptions.noReplay(location) }
        if DefaultTrialReceipt.required(for: plan.draft.input), self.output == nil {
            throw OpsError(code: .usageError, message: "Provide a new private --output path to retain the free trial ID and Apple-selected start date for verification. No request was sent.")
        }
        let output = try self.output.map(ManagedArtifacts.responsePath)
        let authorization: APIMutationAuthorization
        if let path = authorizationPath { authorization = try APIMutationFiles.readAuthorization(at: URL(fileURLWithPath: path)) }
        else {
            authorization = try APITerminalConfirmation.confirm(plan: plan, runID: prior.runID)
            let destination = authorizationOutput.map { URL(fileURLWithPath: $0) }
                ?? store.url.deletingLastPathComponent().appendingPathComponent("authorizations/" + authorization.authorizationID + ".authorization.json")
            try APIMutationFiles.writeAuthorization(authorization, plan: plan, runID: prior.runID, at: Date(), to: destination)
        }
        try authorization.validate(plan: plan, runID: prior.runID, at: Date())
        let flags = try credentials.flags(project: plan.draft.policyContext?.projectID ?? plan.draft.routingProject, capability: KeyCapability(rawValue: plan.draft.input.operationID))
        let identity = try ASCCredentialsResolver.identity(flags: flags)
        guard identity == plan.draft.account else { throw OpsError(code: .authorizationError, message: "Public credential identifiers changed from the sealed API plan.") }
        let transport: any ASCTransporting
        if let override = ASCOverrides.transport { transport = override }
        else {
            let resolved = try ASCCredentialsResolver.resolve(flags: flags)
            guard resolved.identity == identity else {
                throw OpsError(code: .authorizationError, message: "Credential identifiers changed during API execution setup.")
            }
            transport = URLSessionASCTransport(tokenProvider: ASCTokenProvider(credentials: resolved))
        }
        let input = plan.draft.input
        let prepared = try catalog.requestBuilder().prepare(input)
        guard let operation = catalog.operations.first(where: { $0.operationID == input.operationID }) else {
            throw OpsError(code: .configurationError, message: "The sealed operation is missing from the locked catalog.")
        }
        let scoped = OperationAccessTransport(base: transport, operation: input.operationID, method: prepared.method,
            path: prepared.percentEncodedPath, app: OperationAccess.appID(input: input, operation: operation, policy: plan.draft.policyContext), identity: identity)
        let result: OfficialAPIMutationExecution.Result
        do {
            result = try await OfficialAPIMutationExecution(transport: scoped, identity: identity, catalog: catalog,
            projectPolicy: CurrentReleaseProjectPolicyProvider(registryDirectory: registryDirectory))
                .apply(plan: plan, authorization: authorization, store: store)
        } catch let error as OpsError where error.details?["httpStatus"] == .int(403) && error.details?["status"] != nil {
            let local = try LocalConfiguration.loadIfPresent()?.configuration
            let project = plan.draft.policyContext?.projectID ?? plan.draft.routingProject
            let capability = KeyCapability(rawValue: input.operationID)
            let route = capability.flatMap { cap in project.flatMap { local?.projects[$0]?.capabilityProfiles[cap] } ?? local?.capabilityProfiles[cap] }
            var details = error.details ?? [:]
            details["operationID"] = .string(input.operationID)
            details["keyID"] = .string(identity.keyID)
            let selected = local?.credentialProfileName(explicit: credentials.profile, project: project, capability: capability)
            let profile = selected.flatMap { name -> String? in
                guard let candidate = try? local?.credentialProfile(explicit: name, project: nil),
                      candidate.identity == identity else { return nil }
                return name
            }
            details["selectedProfile"] = profile.map(JSONValue.string) ?? .null
            details["configuredRoute"] = route.map(JSONValue.string) ?? .null
            details["artifacts"] = location.json
            details["nextAction"] = (try? ManagedArtifacts.inspect(location)["nextAction"]) ?? .object(["kind": "blocked", "reason": "Inspect this exact denied attempt before planning another write."])
            throw OpsError(code: error.code, message: "ASC denied \(input.operationID) for \(profile ?? identity.keyID). Configured route: \(route ?? "none"). Review this attempt before preparing another authorized plan with --profile or an explicit capability route.", details: details)
        } catch let error as OpsError {
            var details = error.details ?? [:]
            details["artifacts"] = location.json
            if case .protectedOperation(let context)? = plan.draft.policyContext, context.isInternalEnrollment,
               (try? store.load(plan: plan).head) == prior.head {
                let reason = error.message + " No invitation was sent. Retry api run apply only if the checks can pass and the grant is valid, or cancel this run."
                details["nextAction"] = OfficialAPIRunOptions.enrollmentRecovery("cancel", location, reason: reason)
            } else {
                details["nextAction"] = (try? ManagedArtifacts.inspect(location)["nextAction"]) ?? .object(["kind": "blocked", "reason": "Inspect this exact attempt; never repeat an unresolved dispatch."])
            }
            throw OpsError(code: error.code, message: error.message, details: details)
        }
        if let output, try !SecureLocalFile.publishPrivate(result.response.body, at: output, replacingExisting: false) {
            throw OpsError(code: .configurationError, message: "The API returned success but its response output was occupied concurrently. Read run status; never resend.",
                details: ["artifacts": location.json, "nextAction": (try? ManagedArtifacts.inspect(location)["nextAction"]) ?? .null])
        }
        var outputFacts: [String: JSONValue] = ["httpStatus": .int(result.response.statusCode),
            "responseBytes": .int(result.response.body.count),
            "responseSHA256": .string(SHA256.hash(data: result.response.body).map { String(format: "%02x", $0) }.joined())]
        outputFacts.merge(result.validation.json) { $1 }
        var trial: DefaultTrialReceipt?
        if let facts = result.businessObservation {
            outputFacts["businessObservation"] = .object(facts)
        } else if plan.supportsAPIObservation {
            do {
                trial = result.validation.passed
                    ? DefaultTrialReceipt(plan: plan, journal: result.journal, bytes: result.response.body) : nil
                if DefaultTrialReceipt.required(for: input), trial == nil {
                    outputFacts["businessObservation"] = ["state": "unknown", "writes": 0,
                        "operationID": .string(input.operationID), "creationAttributionVerified": false,
                        "reason": .string(DefaultTrialReceipt.unverifiable)]
                } else {
                    outputFacts["businessObservation"] = .object(try await OfficialMutationObservation.read(
                        plan: plan, identity: identity, transport: transport, catalog: catalog, createdID: result.journal.createdResourceID,
                        defaultTrial: trial))
                }
            } catch let error as OpsError where plan.supportsAPIObservation && error.details?["httpStatus"] != nil {
                var facts: [String: JSONValue] = ["state": "unknown", "writes": 0,
                    "reason": .string("Readback failed. " + error.message + " Recheck with api run observe when resolved. Do not repeat the write.")]
                facts["httpStatus"] = error.details?["httpStatus"]
                facts["retryAfterSeconds"] = error.details?["retryAfterSeconds"]
                outputFacts["businessObservation"] = .object(facts)
            } catch {
                outputFacts["businessObservation"] = ["state": "unknown"]
            }
        }
        var journal = result.journal
        if case .object(let facts)? = outputFacts["businessObservation"] {
            journal = try store.recordObservation(plan: plan, journal: journal, facts: facts, at: Date())
        }
        var artifacts = location
        artifacts.outputPath = output
        try OfficialAPIRunOptions.emit(journal, command: "apply", location: artifacts, observedPlan: plan, trialReceipt: trial, extra: outputFacts)
    }
}
