import PellarASC
import PellarCore
import Darwin
import Foundation

/// Key bytes are read only to sign a probe.
struct FoundKey: Equatable, Sendable {
    let keyID: String
    let kind: APICredentialIdentity.Kind
    let path: String
    let label: String?
    /// Group/other can read it; the credential reader refuses such a file.
    let exposed: Bool
    /// Outside the directories altool and Pellar search, e.g. ~/Downloads.
    let stray: Bool
}

enum KeyDiscovery {
    /// altool's key directories, then where a browser saves the one-time download.
    static func directories(home: String, environment: [String: String]) -> [(path: String, standard: Bool)] {
        var result = [
            (home + "/.appstoreconnect/private_keys", true), (home + "/.appstoreconnect", true),
            (home + "/private_keys", true), (home + "/.private_keys", true),
        ]
        if let custom = environment["API_PRIVATE_KEYS_DIR"], custom.hasPrefix("/") {
            result.append((URL(fileURLWithPath: custom).standardized.path, true))
        }
        result.append((home + "/Downloads", false))
        return result
    }

    /// Apple's download names; a browser may add " (1)" to a repeat download.
    static func identify(path: String, standard: Bool) -> FoundKey? {
        let pattern = #/(AuthKey|ApiKey)_([A-Z0-9]{10})(?:_([^ ]+))?(?: \(\d+\))?\.p8/#
        guard let match = try? pattern.wholeMatch(in: (path as NSString).lastPathComponent) else { return nil }
        var metadata = stat()
        guard lstat(path, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG, metadata.st_uid == getuid() else {
            return nil
        }
        return FoundKey(
            keyID: String(match.output.2), kind: match.output.1 == "AuthKey" ? .team : .individual, path: path,
            label: match.output.3.map(String.init), exposed: metadata.st_mode & 0o077 != 0, stray: !standard)
    }

    /// One entry per key ID; explicit paths first, then standard locations.
    static func scan(home: String, environment: [String: String], explicit: [String], discover: Bool = true) throws -> [FoundKey] {
        let directories = directories(home: home, environment: environment)
        func standard(_ path: String) -> Bool {
            directories.contains { $0.standard && $0.path == (path as NSString).deletingLastPathComponent }
        }
        var found: [String: FoundKey] = [:]
        for path in explicit {
            try LocalConfiguration.requireAbsoluteNormalized(path, "--key")
            guard let key = identify(path: path, standard: standard(path)) else {
                throw OpsError(code: .usageError,
                    message: "--key must be a regular file you own named as Apple downloads it: AuthKey_<KEYID>.p8 or ApiKey_<KEYID>.p8.")
            }
            found[key.kind.rawValue + ":" + key.keyID] = found[key.kind.rawValue + ":" + key.keyID] ?? key
        }
        guard discover else { return found.values.sorted { $0.keyID < $1.keyID } }
        let environmentPaths = ["ASC_PRIVATE_KEY_PATH", "APP_STORE_CONNECT_API_KEY_KEY_FILEPATH"]
            .compactMap { environment[$0] }.filter { $0.hasPrefix("/") }
        for path in environmentPaths {
            if let key = identify(path: path, standard: true) { found[key.kind.rawValue + ":" + key.keyID] = found[key.kind.rawValue + ":" + key.keyID] ?? key }
        }
        for (directory, isStandard) in directories {
            let entries = (try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? []
            for name in entries.sorted() {
                if let key = identify(path: directory + "/" + name, standard: isStandard) {
                    found[key.kind.rawValue + ":" + key.keyID] = found[key.kind.rawValue + ":" + key.keyID] ?? key
                }
            }
        }
        return found.values.sorted { $0.keyID < $1.keyID }
    }
}

/// What one issuer/key pair proved against App Store Connect, read-only.
struct KeyAccess: Equatable, Sendable {
    enum State: String, Sendable { case verified, denied, unverified }
    var apps: State = .unverified
    var capabilities: [KeyCapability: State] = [:]
    var rejected = false
    var detail: String?

    /// Apple's answer to the app read: 200 or 403 accepts the key with its issuer, 401 rejects it; anything else proves nothing.
    var issuerVerdict: LocalConfiguration.IssuerStatus? {
        apps != .unverified ? .verified : rejected ? .rejected : nil
    }

    var json: JSONValue {
        var fields: [String: JSONValue] = ["apps": .string(apps.rawValue), "rejected": .bool(rejected)]
        for capability in KeyCapability.probed {
            fields[capability.rawValue] = .string((capabilities[capability] ?? .unverified).rawValue)
        }
        fields["detail"] = detail.map(JSONValue.string) ?? .null
        fields["permissionScope"] = CredentialPresentation.analyticsPermissions(readStatus: (capabilities[.analyticsReports] ?? .unverified).rawValue)
        return .object(fields)
    }
}

enum KeyProbe {
    @TaskLocal static var transport: (@Sendable (APICredentialIdentity) -> any ASCTransporting)?

    /// A report probe must never infer its target from the first visible app.
    static func run(identity: APICredentialIdentity, privateKeyPath: String,
                    appID: String? = nil, goal: SetupProgress.Goal = .configure) async -> KeyAccess {
        var access = KeyAccess()
        guard (try? identity.validated()) != nil else { access.detail = "Credential identity is invalid."; return access }
        if goal == .reports, appID?.isEmpty != false {
            access.detail = "Analytics read verification requires an exact app ID."
            return access
        }
        let wire: any ASCTransporting
        if let transport { wire = transport(identity) }
        else if let shared = ASCOverrides.transport { wire = shared }
        else {
            do {
                let profile = ASCLocalProfile(name: "setup", identity: identity, privateKeyPath: privateKeyPath)
                let credentials = try ASCCredentialsResolver.resolve(flags: .init(exactProfile: profile))
                wire = URLSessionASCTransport(tokenProvider: ASCTokenProvider(credentials: credentials))
            } catch {
                access.detail = (error as? OpsError)?.message ?? "the key could not be loaded"
                return access
            }
        }
        let client = ASCClient(transport: wire)
        do {
            if let appID {
                let app = try await client.getApp(id: appID)
                guard app.id == appID else {
                    throw OpsError(code: .remoteStateError, message: "App read returned a different app ID.")
                }
            } else {
                _ = try await client.listApps(limit: 1, cursor: nil)
            }
            access.apps = .verified
        } catch let error as OpsError where error.code == .authenticationError {
            access.rejected = true
            access.detail = "App Store Connect rejected this credential identity (HTTP 401): check the key kind and selected key metadata"
            return access
        } catch let error as OpsError where error.code == .authorizationError {
            access.apps = .denied
        } catch {
            access.detail = (error as? OpsError)?.message ?? "App Store Connect could not be reached"
            return access
        }
        if goal == .reports, let appID {
            do {
                let scoped = OperationAccessTransport(base: wire, operation: "apps_analyticsReportRequests_getToManyRelated",
                    method: "GET", path: "/v1/apps/\(appID)/analyticsReportRequests", app: appID,
                    identity: identity)
                try await ASCClient(transport: scoped).probeAnalyticsAccess(appID: appID)
                access.capabilities[.analyticsReports] = .verified
            } catch let error as OpsError where error.code == .authenticationError {
                access.rejected = true
                access.detail = "App Store Connect rejected the selected identity during Analytics verification (HTTP 401)."
                access.capabilities[.analyticsReports] = .unverified
            } catch let error as OpsError where error.code == .authorizationError {
                access.capabilities[.analyticsReports] = .denied
            } catch {
                access.capabilities[.analyticsReports] = .unverified
                access.detail = (error as? OpsError)?.message ?? "Analytics read access could not be verified."
            }
        }
        return access
    }
}

struct InitQuestion: Equatable, Sendable {
    let id: String
    let prompt: String
    /// Nil for free text.
    let options: [String]?

    var json: JSONValue {
        .object(["id": .string(id), "prompt": .string(prompt),
                 "options": options.map { .array($0.map(JSONValue.string)) } ?? .null])
    }
}

/// Reads establish access evidence, never authority for a write.
struct KeySetup {
    var configuration: LocalConfiguration
    let home: String
    let environment: [String: String]
    let explicitKeys: [String]
    let answers: [String: String]
    let probe: Bool
    let goal: SetupProgress.Goal
    let selectedProfile: String?
    let project: String?
    let appID: String?

    private(set) var questions: [InitQuestion] = []
    private(set) var notes: [String] = []
    private(set) var keyReports: [JSONValue] = []
    /// `{keyID, from, to}` for every key file this run moved.
    private(set) var keyFilesMoved: [JSONValue] = []
    private(set) var access: [String: KeyAccess] = [:]
    private var probes: [String: KeyAccess] = [:]
    private let initialConfiguration: LocalConfiguration
    /// Corrections to existing profiles; saved even while other questions remain.
    private var amendedProfiles: [String: LocalConfiguration.Profile] = [:]
    /// Set when a rejected key needs the owner rather than an answer.
    private(set) var blocked: CredentialRejection?
    private var identities: [String: ASCLocalProfile] = [:]
    private var newProfiles: [String: (keyID: String, hint: String?)] = [:]
    private(set) var profileNames: [JSONValue] = []
    private(set) var cancelled = false
    var complete: Bool { questions.isEmpty && !cancelled }
    private var savedProfiles: [String: LocalConfiguration.Profile] {
        initialConfiguration.profiles.merging(amendedProfiles) { _, amended in amended }
    }

    init(configuration: LocalConfiguration, home: String, environment: [String: String],
         explicitKeys: [String], answers: [String: String], probe: Bool,
         goal: SetupProgress.Goal, selectedProfile: String?, project: String?, appID: String?) {
        self.configuration = configuration
        self.initialConfiguration = configuration
        self.home = home
        self.environment = environment
        self.explicitKeys = explicitKeys
        self.answers = answers
        self.probe = probe
        self.goal = goal
        self.selectedProfile = selectedProfile
        self.project = project
        self.appID = appID
    }

    private static let keyPathPrompt = """
        Enter the local path to your downloaded .p8 file (for example, ~/Downloads/AuthKey_ABCDEFGHIJ.p8). Keep the file contents on your Mac.
        Need a key? In App Store Connect, an Account Holder or Admin can create a team key under Users and Access > Integrations > Team Keys.
        For an individual key, use your username > Edit Profile > Individual API Key if your account has permission.
        https://developer.apple.com/help/app-store-connect/get-started/app-store-connect-api
        """
    static let keyHome = ".appstoreconnect/private_keys"

    private mutating func probed(identity: APICredentialIdentity, path: String,
                                 goal: SetupProgress.Goal = .configure) async -> KeyAccess {
        let scopedApp = appID
        if self.goal == .reports, scopedApp?.isEmpty != false { return KeyAccess() }
        guard let cacheKey = try? CanonicalJSON.sha256(of: [identity.json, .string(path), .string(goal.rawValue), .string(scopedApp ?? "")]) else {
            var result = KeyAccess(); result.detail = "Credential identity could not be validated."; return result
        }
        if let cached = probes[cacheKey] { return cached }
        let result = await KeyProbe.run(identity: identity, privateKeyPath: path,
                                        appID: scopedApp, goal: goal)
        probes[cacheKey] = result
        return result
    }

    private func answer(_ id: String, options: [String]? = nil) throws -> String? {
        guard let value = answers[id] else { return nil }
        if let options, !options.contains(value) {
            throw OpsError(code: .usageError, message: "--answer \(id) must be one of \(options.joined(separator: ", ")).")
        }
        return value
    }

    private mutating func ask(_ id: String, _ prompt: String, options: [String]? = nil) {
        questions.append(InitQuestion(id: id, prompt: prompt, options: options))
    }

    /// A profile name not yet in the configuration; an existing profile is
    /// never replaced.
    private func uniqueName(_ base: String, keyID: String) -> String {
        var name = String(InitCommand.sanitized(base).prefix(48))
        if name.isEmpty { name = "key-\(keyID.lowercased())" }
        var candidate = name
        var suffix = 2
        while configuration.hasProfile(candidate) {
            candidate = "\(name)-\(suffix)"
            suffix += 1
        }
        return candidate
    }

    private var taskCapability: KeyCapability? {
        guard goal == .reports else { return nil }
        if let exact = KeyCapability(rawValue: "apps_analyticsReportRequests_getToManyRelated"),
           configuration.projects[project ?? ""]?.capabilityProfiles[exact] != nil
            || configuration.capabilityProfiles[exact] != nil {
            return exact
        }
        return .analyticsReports
    }

    private var taskProfileName: String? {
        configuration.credentialProfileName(explicit: selectedProfile, project: project, capability: taskCapability)
    }

    mutating func run() async throws {
        let analyticsRouteAnswer = answers.keys.contains {
            $0 == "route_analytics_reports" || ($0.hasPrefix("route_") && $0.contains("analyticsReport"))
        }
        if goal != .reports, analyticsRouteAnswer {
            throw OpsError(code: .usageError, message: "Analytics routing is configured only for a reports goal.")
        }
        for (id, value) in answers where id.hasPrefix("issuer_") && UUID(uuidString: value) == nil {
            throw OpsError(code: .usageError, message: "--answer \(id) must be the issuer ID, a UUID.")
        }
        notes.append("Configuration stores identifiers, paths and selection routes, not key bytes. Moved keys use ~/\(Self.keyHome) with their AuthKey_ or ApiKey_ name (0600); keep an owner-managed archive separately. Existing configured paths are retained.")
        if goal == .reports { notes.append(CredentialPresentation.analyticsBoundary) }
        let configuredTask = taskProfileName
        var explicit = explicitKeys
        if let path = answers["key_path"] { explicit.append((path as NSString).expandingTildeInPath) }
        let discover = configuration.profiles.isEmpty && configuredTask == nil && explicit.isEmpty
        let names = configuredTask.map { [$0] } ?? configuration.profiles.keys.sorted()
        for name in names {
            do {
                if let profile = try configuration.credentialProfile(explicit: name, project: nil) {
                    identities[name] = profile
                }
            } catch {
                if name == configuredTask { throw error }
                notes.append("profile \(name) cannot be read: \((error as? OpsError)?.message ?? "invalid")")
            }
        }
        if identities.isEmpty, !configuration.profiles.isEmpty, explicit.isEmpty {
            throw OpsError(code: .configurationError,
                message: "No configured identity could be resolved. Select or repair an existing profile, or pass an explicit --key.")
        }
        let ascDirectory = home + "/.appstoreconnect"
        let configFiles = discover && identities.isEmpty
            ? ((try? FileManager.default.contentsOfDirectory(atPath: ascDirectory)) ?? []).sorted() : []
        for name in configFiles
            where name.hasSuffix(".json") {
            let path = ascDirectory + "/" + name
            guard let loaded = try? ASCLocalProfile.load(name: "probe", configPath: path),
                  !identities.values.contains(where: { $0.identity == loaded.identity }) else { continue }
            let profileName = uniqueName("key-\(loaded.identity.keyID.lowercased())", keyID: loaded.identity.keyID)
            newProfiles[profileName] = (loaded.identity.keyID, String(name.dropLast(5)))
            configuration.profiles[profileName] = .ascConfig(path: path)
            identities[profileName] = ASCLocalProfile(
                name: profileName, identity: loaded.identity, privateKeyPath: loaded.privateKeyPath)
        }

        var issuers: [String] = []
        func remember(_ issuer: String?) { if let issuer, !issuer.isEmpty, !issuers.contains(issuer) { issuers.append(issuer) } }
        identities.values.sorted { $0.name < $1.name }.forEach { if case .team(let issuer, _) = $0.identity { remember(issuer) } }
        remember(environment["ASC_ISSUER_ID"])
        remember(environment["APP_STORE_CONNECT_API_KEY_ISSUER_ID"])
        let environmentPairs = [("ASC_KEY_ID", "ASC_ISSUER_ID"),
                                ("APP_STORE_CONNECT_API_KEY_KEY_ID", "APP_STORE_CONNECT_API_KEY_ISSUER_ID")]
            .compactMap { pair -> (String, String)? in
                guard let key = environment[pair.0], let issuer = environment[pair.1], !issuer.isEmpty else { return nil }
                return (key, issuer)
            }

        let found = try KeyDiscovery.scan(home: home, environment: environment, explicit: explicit,
                                          discover: discover && identities.isEmpty)
        if !explicit.isEmpty {
            let requestedIDs = Set(found.map(\.keyID))
            for name in configuration.profiles.keys.sorted() where identities[name] == nil {
                guard let identity = try? configuration.credentialProfile(explicit: name, project: nil),
                      requestedIDs.contains(identity.identity.keyID) else { continue }
                identities[name] = identity
            }
        }

        try applyIssuerAnswers(found: found)
        // Every placement answer is checked before the first file moves.
        for key in found where key.stray || key.exposed {
            _ = try answer("key_\(key.keyID)", options: Self.placementOptions(key))
        }

        for key in found {
            if let existing = identities.sorted(by: { $0.key < $1.key }).first(where: { $0.value.identity.keyID == key.keyID && $0.value.identity.kind == key.kind }) {
                keyReports.append(report(key, status: "configured", profile: existing.key))
                continue
            }
            var path = key.path
            if key.stray || key.exposed {
                let id = "key_\(key.keyID)"
                let options = Self.placementOptions(key)
                guard let choice = try answer(id, options: options) else {
                    let prompt = switch (key.stray, key.exposed) {
                    case (true, false):
                        "Found \(key.path). Move it to ~/\(Self.keyHome) (mode 0600), use it where it is unchanged, or ignore it?"
                    case (true, true):
                        "Found \(key.path), readable by other users (it will be refused as is). Move it to ~/\(Self.keyHome) "
                            + "(mode 0600), restrict it to mode 0600 where it is, or ignore it?"
                    default:
                        "\(key.path) is readable by other users and will be refused. Restrict it to mode 0600, or ignore it?"
                    }
                    ask(id, prompt, options: options)
                    keyReports.append(report(key, status: "needs_answer", profile: nil))
                    continue
                }
                if choice == "ignore" {
                    keyReports.append(report(key, status: "ignored", profile: nil))
                    continue
                }
                if choice == "move" {
                    path = try Self.move(key, home: home)
                    keyFilesMoved.append(.object(["keyID": .string(key.keyID), "from": .string(key.path), "to": .string(path)]))
                }
                if choice == "move" || choice == "chmod", Darwin.chmod(path, 0o600) != 0 {
                    throw OpsError(code: .configurationError, message: "Cannot restrict \(path) to mode 0600.")
                }
            }

            let identity: APICredentialIdentity
            var issuerStatus = LocalConfiguration.IssuerStatus.unverified
            if key.kind == .individual {
                identity = .individual(keyID: key.keyID)
            } else {
                var issuer: String?
                var rejectedIssuer: String?
                let issuerID = "issuer_\(key.keyID)"
                if let given = try answer(issuerID) {
                    let verdict = probe ? await probed(identity: .team(issuerID: given, keyID: key.keyID), path: path).issuerVerdict : nil
                    if verdict == .rejected { rejectedIssuer = given } else { issuer = given }
                    issuerStatus = verdict ?? .unverified
                } else if let paired = environmentPairs.first(where: { $0.0 == key.keyID }) {
                    issuer = paired.1
                } else if probe {
                    for candidate in issuers {
                        guard await probed(identity: .team(issuerID: candidate, keyID: key.keyID), path: path).issuerVerdict == .verified else { continue }
                        issuer = candidate
                        issuerStatus = .verified
                        break
                    }
                } else if issuers.count == 1 {
                    issuer = issuers[0]
                    notes.append("key \(key.keyID) reuses the only known issuer ID unverified (issuer IDs are per team)")
                }
                guard let issuer else {
                    questions.append(Self.issuerQuestion(keyID: key.keyID, rejected: rejectedIssuer))
                    keyReports.append(report(key, status: "needs_answer", profile: nil, path: path))
                    continue
                }
                identity = .team(issuerID: issuer, keyID: key.keyID)
            }
            let name = uniqueName("key-\(key.keyID.lowercased())", keyID: key.keyID)
            newProfiles[name] = (key.keyID, key.label)
            configuration.profiles[name] = .inline(identity: identity, privateKeyPath: path, issuerStatus: issuerStatus)
            identities[name] = ASCLocalProfile(name: name, identity: identity, privateKeyPath: path)
            keyReports.append(report(key, status: "added", profile: name, path: path))
        }

        try validateNamingAnswers()

        if identities.isEmpty {
            if questions.isEmpty {
                ask("key_path", Self.keyPathPrompt)
            }
            retainPendingConfiguration()
            return
        }

        try chooseRoutes()
        try chooseDefault(names: identities.keys.sorted())
        if probe, questions.isEmpty, let name = taskProfileName,
           let identity = try configuration.credentialProfile(explicit: name, project: nil) {
            let result = await probed(identity: identity.identity, path: identity.privateKeyPath, goal: goal)
            access[name] = result
            let stored = configuration.profiles[name]
            if let verdict = result.issuerVerdict { amend(name) { $0.recordIssuer(verdict, profile: name) } }
            if result.issuerVerdict == .rejected {
                switch CredentialRejection(profile: name, identity: identity.identity, stored: stored, configuration: configuration) {
                case .issuer(let question): questions.append(question)
                case let rejection: blocked = rejection
                }
            } else if result.rejected {
                notes.append("profile \(display(name)): \(result.detail ?? "rejected")")
            } else if result.apps == .unverified, let detail = result.detail {
                notes.append("profile \(display(name)) unverified: \(detail)")
            }
        }
        if questions.isEmpty { try nameProfiles() }
        else { retainPendingConfiguration() }
    }

    private mutating func amend(_ name: String, _ change: (inout LocalConfiguration) throws -> Void) rethrows {
        try change(&configuration)
        if initialConfiguration.profiles[name] != nil { amendedProfiles[name] = configuration.profiles[name] }
    }

    /// `issuer_<KEYID>` is never ignored: it corrects a configured team key whose issuer
    /// Apple has not verified, names a key being imported, or fails.
    private mutating func applyIssuerAnswers(found: [FoundKey]) throws {
        for (id, given) in answers.sorted(by: { $0.key < $1.key }) where id.hasPrefix("issuer_") {
            let keyID = String(id.dropFirst("issuer_".count))
            let owners = initialConfiguration.profiles.keys.sorted().filter {
                (try? initialConfiguration.credentialProfile(explicit: $0, project: nil))?.identity.keyID == keyID
            }
            if owners.isEmpty {
                guard let key = found.first(where: { $0.keyID == keyID }) else {
                    throw OpsError(code: .usageError, message: "--answer \(id) matches no configured or discovered key.")
                }
                guard key.kind == .team else {
                    throw OpsError(code: .usageError, message: "Individual keys do not accept an issuer answer.")
                }
                guard answers["key_" + keyID] != "ignore" else {
                    throw OpsError(code: .usageError, message: "--answer \(id) names a key you chose to ignore.")
                }
                continue
            }
            let task = taskProfileName
            guard let name = owners.first(where: { $0 == task }) ?? (owners.count == 1 ? owners[0] : nil) else {
                throw OpsError(code: .usageError, message: "Key \(keyID) has several profiles (\(owners.joined(separator: ", "))); "
                    + "correct one with `pellar profiles update <name> --issuer-id \(given)`.")
            }
            if case .inline(.team(let stored, _), _, .verified)? = configuration.profiles[name], stored != given {
                throw OpsError(code: .usageError, message: "App Store Connect verified issuer ID \(stored) for key \(keyID) (profile \(name)), "
                    + "so an answer cannot replace it. If it really changed, run `pellar profiles update \(name) --issuer-id \(given)`.")
            }
            try amend(name) { try $0.replaceIssuer(given, profile: name) }
            if identities[name] != nil { identities[name] = try configuration.credentialProfile(explicit: name, project: nil) }
        }
    }

    static func issuerQuestion(keyID: String, rejected issuer: String?) -> InitQuestion {
        let location = "App Store Connect > Users and Access > Integrations > App Store Connect API, shown above the key list (one per team)"
        guard let issuer else { return InitQuestion(id: "issuer_" + keyID, prompt: "Issuer ID for key \(keyID): \(location).", options: nil) }
        return InitQuestion(id: "issuer_" + keyID, prompt: "App Store Connect rejected key \(keyID) with issuer ID \(issuer) (HTTP 401). "
            + "Enter the correct issuer ID from \(location). If the key was revoked or is wrong, add a new key with --key instead.", options: nil)
    }

    private mutating func chooseDefault(names: [String]) throws {
        if let given = try answer("default_profile") {
            if awaitingProfile(for: given) { return }
            configuration.defaultProfile = try selected(given)
            return
        }
        if taskProfileName != nil { return }
        // A readable identity does not establish release authority.
        if names.count == 1 {
            configuration.defaultProfile = names[0]
        } else if names.isEmpty {
            ask("key_path", Self.keyPathPrompt)
        } else {
            ask("default_profile", "Which key should Pellar use by default?",
                options: names.map(display))
        }
    }

    private mutating func chooseRoutes() throws {
        var capabilities = Set(KeyCapability.probed)
        for answerID in answers.keys where answerID.hasPrefix("route_") {
            guard let capability = KeyCapability(rawValue: String(answerID.dropFirst(6))) else {
                throw OpsError(code: .usageError, message: "Unknown capability route in --answer.")
            }
            capabilities.insert(capability)
        }
        for capability in capabilities.sorted() {
            let id = "route_\(capability.rawValue)"
            if let given = try answer(id) {
                if awaitingProfile(for: given) { continue }
                configuration.capabilityProfiles[capability] = given == "none" ? nil : try selected(given)
                continue
            }
        }
    }

    /// The user's selected key cannot be resolved to its new profile until placement and issuer choices finish.
    private func awaitingProfile(for selection: String) -> Bool {
        ProfileName.isKeyID(selection) && questions.contains { $0.id == "key_" + selection || $0.id == "issuer_" + selection }
    }

    private func display(_ name: String) -> String { newProfiles[name]?.keyID ?? name }

    /// Never infer identity from capitalization.
    private func selected(_ value: String) throws -> String {
        if initialConfiguration.profiles[value] != nil { return value }
        if ProfileName.isKeyID(value) {
            var candidates = identities
            for name in initialConfiguration.profiles.keys where candidates[name] == nil {
                if let identity = try? initialConfiguration.credentialProfile(explicit: name, project: nil) {
                    candidates[name] = identity
                }
            }
            let matches = candidates.filter { $0.value.identity.keyID == value }.keys.sorted()
            if matches.count == 1 { return matches[0] }
            if matches.count > 1 {
                throw OpsError(code: .usageError, message: "Key ID \(value) has multiple profiles; give a configured name: \(matches.joined(separator: ", ")).")
            }
        }
        throw OpsError(code: .usageError, message: "Unknown profile or key ID. Give an exact configured profile name or a discovered Apple key ID.")
    }

    private func validateNamingAnswers() throws {
        var requested: [String: String] = [:]
        let pending = Set(keyReports.compactMap { item -> String? in
            guard case .object(let fields) = item, fields["status"] == .string("needs_answer"),
                  case .string(let id)? = fields["keyID"] else { return nil }
            return id
        })
        for (id, value) in answers where id.hasPrefix("name_") {
            let keyID = String(id.dropFirst(5))
            try ProfileName.require(value)
            let matches = identities.filter { $0.value.identity.keyID == keyID }.keys.sorted()
            guard ProfileName.isKeyID(keyID), !matches.isEmpty || pending.contains(keyID) else {
                throw OpsError(code: .usageError, message: "Naming answer refers to an unknown or ignored key ID.")
            }
            if matches.count > 1 {
                throw OpsError(code: .usageError, message: "This key ID has multiple profiles; use profiles rename with a name.")
            }
            if let name = matches.first, newProfiles[name] == nil, value != name {
                throw OpsError(code: .usageError, message: "An existing profile is never renamed by init; use profiles rename.")
            }
            if initialConfiguration.profiles[value] != nil, !matches.contains(value) {
                throw OpsError(code: .usageError, message: "The requested profile name is already in use.")
            }
            if let previous = requested[value], previous != keyID {
                throw OpsError(code: .usageError, message: "Two keys cannot be given the same profile name.")
            }
            requested[value] = keyID
        }
    }

    private func nameReport(keyID: String?, name: String?, suggested: String?, source: String?,
                            reason: String?, status: String, collision: String? = nil) -> JSONValue {
        .object(["id": keyID.map { .string("name_" + $0) } ?? .null,
            "keyID": keyID.map(JSONValue.string) ?? .null, "name": name.map(JSONValue.string) ?? .null,
            "suggestedName": suggested.map(JSONValue.string) ?? .null,
            "nameSource": source.map(JSONValue.string) ?? .null,
            "suggestionReason": reason.map(JSONValue.string) ?? .null, "status": .string(status),
            "collisionWith": collision.map(JSONValue.string) ?? .null])
    }

    private func retainedReports() -> [JSONValue] {
        initialConfiguration.profiles.keys.sorted().map {
            nameReport(keyID: identities[$0]?.identity.keyID, name: $0, suggested: nil, source: "existing", reason: nil, status: "retained")
        }
    }

    private mutating func retainPendingConfiguration() {
        let known = Set(identities.values.map(\.identity.keyID))
        let unresolved = keyReports.compactMap { item -> String? in
            guard case .object(let fields) = item, fields["status"] == .string("needs_answer"),
                  case .string(let id)? = fields["keyID"], !known.contains(id) else { return nil }
            return id
        }
        profileNames = retainedReports() + unresolved.map {
            nameReport(keyID: $0, name: nil, suggested: nil, source: nil, reason: nil, status: "pending")
        } + newProfiles.values.sorted { $0.keyID < $1.keyID }.map {
            nameReport(keyID: $0.keyID, name: nil, suggested: nil, source: nil, reason: nil, status: "pending")
        }
        keyReports = keyReports.map { item in
            guard case .object(var fields) = item, case .string(let name)? = fields["profile"], newProfiles[name] != nil else { return item }
            fields["profile"] = .null
            return .object(fields)
        }
        profileNames.sort { Self.reportOrder($0) < Self.reportOrder($1) }
        access = access.filter { initialConfiguration.profiles[$0.key] != nil }
        configuration = initialConfiguration
        configuration.profiles = savedProfiles
    }

    private mutating func nameProfiles() throws {
        var used = Set(initialConfiguration.profiles.keys).union(initialConfiguration.adsProfiles.keys)
        var mapping: [String: String] = [:]
        // Reserve all explicit answers before assigning automatic suggestions.
        for name in newProfiles.keys.sorted() {
            let key = newProfiles[name]!
            if let answer = answers["name_" + key.keyID] {
                guard used.insert(answer).inserted else {
                    throw OpsError(code: .usageError, message: "The requested profile name is already in use.")
                }
                mapping[name] = answer
            }
        }
        let ordered = newProfiles.keys.sorted { lhs, rhs in
            func priority(_ name: String) -> Int {
                if configuration.defaultProfile == name { return 0 }
                return configuration.capabilityProfiles.values.contains(name) ? 1 : 2
            }
            let a = priority(lhs), b = priority(rhs)
            return a == b ? newProfiles[lhs]!.keyID < newProfiles[rhs]!.keyID : a < b
        }
        var reports = retainedReports()
        for name in ordered {
            let key = newProfiles[name]!
            let routes = configuration.capabilityProfiles.filter { $0.value == name }.keys
            var reason: String
            let hint: String
            if configuration.defaultProfile == name { hint = "default"; reason = "default_profile" }
            else if routes.count == 1, routes.first == .analyticsReports {
                hint = "analytics"; reason = "capability_route:analytics_reports"
            } else {
                hint = key.hint ?? "key-" + key.keyID.lowercased()
                reason = key.hint == nil ? "key_id" : "file_hint"
            }
            var base = String(InitCommand.sanitized(hint).prefix(64))
            if !ProfileName.isValid(base) || (base == "default" && configuration.defaultProfile != name) {
                base = "key-" + key.keyID.lowercased()
                reason = "key_id"
            }
            var proposed = base
            var suffix = 2
            while used.contains(proposed) && mapping[name] != proposed {
                let ending = "-\(suffix)"
                proposed = String(base.prefix(64 - ending.count)) + ending
                suffix += 1
            }
            var chosen = mapping[name] ?? proposed
            var source = mapping[name] == nil ? "suggestion" : "answer"
            if mapping[name] == nil, let reply = InitCommand.interactivePrompt() {
                while true {
                    guard let text = reply(InitQuestion(id: "name_" + key.keyID,
                        prompt: "Profile name for key \(key.keyID) [\(proposed)]:", options: nil)) else {
                        cancelled = true
                        retainPendingConfiguration()
                        return
                    }
                    chosen = text.isEmpty ? proposed : text
                    if ProfileName.isValid(chosen), !used.contains(chosen) {
                        source = text.isEmpty ? "suggestion" : "terminal"
                        break
                    }
                    OpsContext.current.channels.err("Invalid or occupied profile name; give another name, or press Enter for the suggestion.")
                }
            }
            mapping[name] = chosen
            used.insert(chosen)
            reports.append(nameReport(keyID: key.keyID, name: chosen, suggested: proposed, source: source,
                reason: reason, status: "created", collision: proposed == base ? nil : base))
        }
        var renamed = savedProfiles
        var renamedAccess = access.filter { initialConfiguration.profiles[$0.key] != nil }
        for (old, new) in mapping {
            renamed[new] = configuration.profiles[old]
            renamedAccess[new] = access[old]
        }
        configuration.profiles = renamed
        configuration.defaultProfile = configuration.defaultProfile.map { mapping[$0] ?? $0 }
        configuration.capabilityProfiles = configuration.capabilityProfiles.mapValues { mapping[$0] ?? $0 }
        access = renamedAccess
        keyReports = keyReports.map { item in
            guard case .object(var fields) = item, case .string(let name)? = fields["profile"], let updated = mapping[name] else { return item }
            fields["profile"] = .string(updated)
            return .object(fields)
        }
        profileNames = reports.sorted { Self.reportOrder($0) < Self.reportOrder($1) }
    }

    private static func reportOrder(_ item: JSONValue) -> String {
        guard case .object(let fields) = item else { return "" }
        let id: String = { if case .string(let value)? = fields["keyID"] { return value }; return "" }()
        let label: String = { if case .string(let value)? = fields["name"] { return value }; return "" }()
        return id + "\u{0}" + label
    }

    private static func placementOptions(_ key: FoundKey) -> [String] {
        key.stray ? ["move", key.exposed ? "chmod" : "keep", "ignore"] : ["chmod", "ignore"]
    }

    /// Into Apple's standard key directory under Apple's filename, never over a file.
    static func move(_ key: FoundKey, home: String) throws -> String {
        let directory = home + "/" + keyHome
        try FileManager.default.createDirectory(
            atPath: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let prefix = key.kind == .team ? "AuthKey" : "ApiKey"
        let target = directory + "/\(prefix)_\(key.keyID).p8"
        guard !FileManager.default.fileExists(atPath: target) else {
            throw OpsError(code: .configurationError, message: "\(target) already exists; not moving \(key.path) over it.")
        }
        guard Darwin.renamex_np(key.path, target, UInt32(RENAME_EXCL)) == 0 else {
            throw OpsError(code: .configurationError, message: "Cannot move \(key.path) to \(target).")
        }
        return target
    }

    private func report(_ key: FoundKey, status: String, profile: String?, path: String? = nil) -> JSONValue {
        .object([
            "keyID": .string(key.keyID), "kind": .string(key.kind.rawValue), "path": .string(path ?? key.path),
            "status": .string(status), "profile": profile.map(JSONValue.string) ?? .null,
        ])
    }
}

/// What a 401 for the selected profile asks of the owner.
enum CredentialRejection: Equatable, Sendable {
    /// A team issuer Apple never accepted with this key: ask for it again.
    case issuer(InitQuestion)
    /// The owner must change something outside an answer; `rerun` says whether the same command then helps.
    case blocked(reason: String, rerun: Bool)

    /// `stored` is the profile as it was before this 401 was recorded.
    init(profile name: String, identity: APICredentialIdentity, stored: LocalConfiguration.Profile?, configuration: LocalConfiguration) {
        let replace = "A revoked or wrong key cannot be repaired: create a new key in App Store Connect, then add and select it with "
            + "`pellar init --key <path-to-new.p8> --answer default_profile=<NEW_KEY_ID>`."
        let bound = configuration.projects.filter { $0.value.profile == name }.keys.sorted()
        let rebind = bound.isEmpty ? "" : " Projects bound to profile \(name) (\(bound.joined(separator: ", "))) also need `--project <id> --profile <new profile>`."
        switch identity {
        case .team(let issuer, let keyID):
            if case .ascConfig(let path)? = stored {
                self = .blocked(reason: "App Store Connect rejected key \(keyID) with issuer ID \(issuer) (HTTP 401). Profile \(name) reads both from \(path): "
                    + "correct the issuer ID there. " + replace + rebind, rerun: true)
            } else if stored?.issuerStatus == .verified {
                self = .blocked(reason: "App Store Connect rejected key \(keyID) (HTTP 401) after accepting it with issuer ID \(issuer), so the key itself is no longer valid. "
                    + replace + rebind, rerun: false)
            } else {
                self = .issuer(KeySetup.issuerQuestion(keyID: keyID, rejected: issuer))
            }
        case .individual(let keyID):
            self = .blocked(reason: "App Store Connect rejected individual key \(keyID) (HTTP 401). " + replace + rebind, rerun: false)
        }
    }
}
