import Foundation
import PellarASC
import PellarCore
import Testing
@testable import PellarCLI

private final class GoalProbeLog: @unchecked Sendable {
    struct Read: Equatable, Sendable {
        let key: String
        let method: String
        let path: String
    }
    private let lock = NSLock()
    private var stored: [Read] = []
    var reads: [Read] { lock.withLock { stored } }
    func record(key: String, request: ASCRequest) {
        lock.withLock { stored.append(.init(key: key, method: request.method, path: request.path)) }
    }
}

private struct GoalProbeWire: ASCTransporting {
    let log: GoalProbeLog
    let key: String
    var analyticsStatus = 200
    var timeout = false
    var returnedApp = "6400000001"

    func send(_ request: ASCRequest) async throws -> ASCResponse {
        log.record(key: key, request: request)
        if timeout { throw URLError(.timedOut) }
        let analytics = request.path.hasSuffix("/analyticsReportRequests")
        let status = analytics ? analyticsStatus : 200
        let app = #"{"type":"apps","id":"\#(returnedApp)","attributes":{"bundleId":"com.example.app","name":"App"}}"#
        let body: String
        if status != 200 {
            body = #"{"errors":[{"status":"\#(status)","code":"FORBIDDEN_ERROR"}]}"#
        } else if analytics {
            body = #"{"data":[]}"#
        } else if request.path == "/v1/apps" {
            body = #"{"data":[\#(app)]}"#
        } else {
            body = #"{"data":\#(app)}"#
        }
        return ASCResponse(statusCode: status, body: Data(body.utf8))
    }
}

private struct GoalSetupHome {
    let root: URL
    let issuer = "00000000-0000-0000-0000-000000000001"
    var environment: [String: String] {
        ["HOME": root.path, "PELLAR_CONFIG": root.appendingPathComponent("config.json").path]
    }
    init() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("pellar-key-goal-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        root = directory.resolvingSymlinksInPath()
    }
    func cleanup() { try? FileManager.default.removeItem(at: root) }
    func key(_ id: String, downloads: Bool = false, kind: APICredentialIdentity.Kind = .team) throws -> String {
        let directory = root.appendingPathComponent(downloads ? "Downloads" : ".appstoreconnect/private_keys")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let prefix = kind == .team ? "AuthKey" : "ApiKey"
        let path = directory.appendingPathComponent("\(prefix)_\(id).p8")
        // Only metadata discovery sees these files; probes use the injected transport.
        try Data("synthetic unread key".utf8).write(to: path)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path)
        return path.path
    }
    func configuration(defaultProfile: String? = "release") -> LocalConfiguration {
        var config = LocalConfiguration.empty
        config.profiles = [
            "release": .inline(identity: .team(issuerID: issuer, keyID: "RELEASEKEY"), privateKeyPath: root.appendingPathComponent("release.p8").path),
            "analytics": .inline(identity: .team(issuerID: issuer, keyID: "ANALYTICS1"), privateKeyPath: root.appendingPathComponent("analytics.p8").path),
        ]
        config.defaultProfile = defaultProfile
        return config
    }
    func run(_ config: LocalConfiguration, goal: SetupProgress.Goal, log: GoalProbeLog,
             selectedProfile: String? = nil, project: String? = nil, appID: String? = "6400000001",
             keys: [String] = [], answers: [String: String] = [:], probe: Bool = true,
             analyticsStatus: Int = 200, timeout: Bool = false, returnedApp: String = "6400000001") async throws -> KeySetup {
        try await ASCOverrides.$environment.withValue(environment) {
            try await KeyProbe.$transport.withValue({ identity in
                GoalProbeWire(log: log, key: identity.keyID, analyticsStatus: analyticsStatus,
                              timeout: timeout, returnedApp: returnedApp)
            }) {
                try await InitCommand.$prompt.withValue(nil) {
                    var setup = KeySetup(configuration: config, home: root.path, environment: environment,
                        explicitKeys: keys, answers: answers, probe: probe,
                        goal: goal, selectedProfile: selectedProfile, project: project, appID: appID)
                    try await setup.run()
                    return setup
                }
            }
        }
    }
}

private extension LocalConfiguration {
    func verified(_ name: String) -> Self {
        var copy = self
        copy.recordIssuer(.verified, profile: name)
        return copy
    }
}

@Suite("Task-scoped key setup")
struct KeySetupGoalTests {
    @Test("individual keys move and reuse without issuer questions or replacement of the team identity")
    func individualKeySetup() async throws {
        let home = try GoalSetupHome()
        defer { home.cleanup() }
        let path = try home.key("PERSONAL01", downloads: true, kind: .individual)
        let config = home.configuration(), log = GoalProbeLog()
        let result = try await home.run(config, goal: .configure, log: log, keys: [path],
            answers: ["key_PERSONAL01": "move"], probe: false)
        #expect(result.complete && result.questions.isEmpty && log.reads.isEmpty)
        let target = home.root.appendingPathComponent(".appstoreconnect/private_keys/ApiKey_PERSONAL01.p8").path
        #expect(!FileManager.default.fileExists(atPath: path) && FileManager.default.fileExists(atPath: target))
        let personal = try #require(result.configuration.profiles.values.first {
            if case .inline(let identity, _, _) = $0 { return identity == .individual(keyID: "PERSONAL01") }; return false
        })
        #expect(personal == .inline(identity: .individual(keyID: "PERSONAL01"), privateKeyPath: target))
        #expect(result.configuration.defaultProfile == config.defaultProfile)
        #expect(try LocalConfiguration.decode(CanonicalJSON.data(for: result.configuration.jsonValue)) == result.configuration)
    }
    @Test("configured non-report goals ignore unrelated keys and Analytics", arguments: [SetupProgress.Goal.configure, .testflight, .appStore])
    func releaseGoalsReuseIdentity(goal: SetupProgress.Goal) async throws {
        let home = try GoalSetupHome()
        defer { home.cleanup() }
        _ = try home.key("UNRELATED1", downloads: true)
        var config = home.configuration()
        config.profiles["unreadable"] = .ascConfig(path: home.root.appendingPathComponent("missing.json").path)
        config.capabilityProfiles[.analyticsReports] = "analytics"
        let log = GoalProbeLog()
        let result = try await home.run(config, goal: goal, log: log)
        #expect(result.complete && result.questions.isEmpty)
        #expect(result.configuration == config.verified("release"))
        #expect(result.access.keys.sorted() == ["release"])
        #expect(result.access["release"]?.capabilities.isEmpty == true)
        #expect(log.reads == [.init(key: "RELEASEKEY", method: "GET", path: "/v1/apps/6400000001")])
    }

    @Test("configure without a target uses only the selected basic app read")
    func basicReadWithoutApp() async throws {
        let home = try GoalSetupHome()
        defer { home.cleanup() }
        let log = GoalProbeLog()
        let result = try await home.run(home.configuration(), goal: .configure, log: log, appID: nil)
        #expect(result.access["release"]?.apps == .verified)
        #expect(log.reads == [.init(key: "RELEASEKEY", method: "GET", path: "/v1/apps")])
    }

    @Test("an explicit or project profile needs no global default", arguments: [false, true])
    func selectedProfileNeedsNoDefault(explicit: Bool) async throws {
        let home = try GoalSetupHome()
        defer { home.cleanup() }
        var config = home.configuration(defaultProfile: nil)
        if !explicit {
            config.projects["sample"] = .init(checkout: nil, profile: "release", keychainLocators: [])
        }
        let log = GoalProbeLog()
        let result = try await home.run(config, goal: .testflight, log: log,
            selectedProfile: explicit ? "release" : nil, project: explicit ? nil : "sample")
        #expect(result.complete && result.configuration == config.verified("release"))
        #expect(log.reads == [.init(key: "RELEASEKEY", method: "GET", path: "/v1/apps/6400000001")])
    }

    @Test("explicit key-ID selection checks every configured identity without probing other profiles")
    func keyIDSelectionChecksConfiguredProfiles() async throws {
        let home = try GoalSetupHome()
        defer { home.cleanup() }
        var config = home.configuration()
        let selectedLog = GoalProbeLog()
        let selected = try await home.run(config, goal: .configure, log: selectedLog,
                                           answers: ["default_profile": "ANALYTICS1"])
        #expect(selected.configuration.defaultProfile == "analytics")
        #expect(selectedLog.reads == [.init(key: "ANALYTICS1", method: "GET", path: "/v1/apps/6400000001")])
        config.profiles["duplicate"] = config.profiles["release"]
        let ambiguousLog = GoalProbeLog()
        do {
            _ = try await home.run(config, goal: .configure, log: ambiguousLog,
                                   answers: ["default_profile": "RELEASEKEY"])
            Issue.record("A duplicate configured key ID was accepted without a profile name")
        } catch let error as OpsError {
            #expect(error.code == .usageError)
        }
        #expect(ambiguousLog.reads.isEmpty)
    }

    @Test("reports reuses the project Analytics route without choosing a global default")
    func reportsProjectRoute() async throws {
        let home = try GoalSetupHome()
        defer { home.cleanup() }
        var config = home.configuration(defaultProfile: nil)
        config.projects["sample"] = .init(checkout: nil, profile: "release", keychainLocators: [],
                                           capabilityProfiles: [.analyticsReports: "analytics"])
        let log = GoalProbeLog()
        let result = try await home.run(config, goal: .reports, log: log, project: "sample")
        #expect(result.complete && result.configuration == config.verified("analytics"))
        #expect(result.access["analytics"]?.capabilities[.analyticsReports] == .verified)
        #expect(log.reads.map(\.key) == ["ANALYTICS1", "ANALYTICS1"])
        #expect(log.reads.map(\.path) == ["/v1/apps/6400000001", "/v1/apps/6400000001/analyticsReportRequests"])
        #expect(log.reads.allSatisfy { $0.method == "GET" })
    }

    @Test("reports uses the exact read route and an explicit profile overrides it")
    func reportsExactRoute() async throws {
        let home = try GoalSetupHome()
        defer { home.cleanup() }
        var config = home.configuration(defaultProfile: nil)
        let operation = try #require(KeyCapability(rawValue: "apps_analyticsReportRequests_getToManyRelated"))
        config.capabilityProfiles[operation] = "analytics"
        config.projects["sample"] = .init(checkout: nil, profile: "release", keychainLocators: [],
                                           capabilityProfiles: [.analyticsReports: "release"])
        let routedLog = GoalProbeLog()
        let routed = try await home.run(config, goal: .reports, log: routedLog, project: "sample")
        #expect(routed.complete && routed.configuration == config.verified("analytics"))
        #expect(routedLog.reads.allSatisfy { $0.key == "ANALYTICS1" })
        let explicitLog = GoalProbeLog()
        let explicit = try await home.run(config, goal: .reports, log: explicitLog,
                                          selectedProfile: "release", project: "sample")
        #expect(explicit.complete && explicit.configuration == config.verified("release"))
        #expect(explicitLog.reads.count == 2 && explicitLog.reads.allSatisfy { $0.key == "RELEASEKEY" })
    }

    @Test("reports without an exact app sends no request")
    func reportsNeedsApp() async throws {
        let home = try GoalSetupHome()
        defer { home.cleanup() }
        let log = GoalProbeLog()
        let result = try await home.run(home.configuration(), goal: .reports, log: log, appID: nil)
        #expect(result.complete)
        #expect(result.access["release"]?.apps == .unverified)
        #expect(result.access["release"]?.capabilities[.analyticsReports] == nil)
        #expect(log.reads.isEmpty)
        let direct = await KeyProbe.$transport.withValue({ identity in GoalProbeWire(log: log, key: identity.keyID) }) {
            await KeyProbe.run(identity: .team(issuerID: home.issuer, keyID: "RELEASEKEY"),
                               privateKeyPath: "/missing/synthetic.p8", goal: .reports)
        }
        #expect(direct.apps == .unverified && direct.capabilities.isEmpty && log.reads.isEmpty)
    }

    @Test("no-probe forbids network during explicit key addition for every goal", arguments: SetupProgress.Goal.allCases)
    func noProbeIsAbsolute(goal: SetupProgress.Goal) async throws {
        let home = try GoalSetupHome()
        defer { home.cleanup() }
        let selected = try home.key("ADDEDKEY01")
        _ = try home.key("UNRELATED1", downloads: true)
        let log = GoalProbeLog()
        let config = home.configuration()
        let result = try await home.run(config, goal: goal, log: log, keys: [selected], probe: false)
        #expect(result.complete && result.access.isEmpty && log.reads.isEmpty)
        #expect(result.configuration.defaultProfile == config.defaultProfile)
        #expect(result.configuration.profiles.count == config.profiles.count + 1)
        #expect(result.configuration.capabilityProfiles.isEmpty)
    }

    @Test("multiple unselected profiles ask before probing and retain the saved configuration")
    func noPrivilegeGuess() async throws {
        let home = try GoalSetupHome()
        defer { home.cleanup() }
        let log = GoalProbeLog()
        let config = home.configuration(defaultProfile: nil)
        let result = try await home.run(config, goal: .testflight, log: log)
        #expect(!result.complete && result.questions.map(\.id) == ["default_profile"])
        #expect(result.configuration == config && log.reads.isEmpty)
    }

    @Test("unreadable configured identities are not replaced by newly discovered keys")
    func unreadableConfigurationIsNotAbsence() async throws {
        let home = try GoalSetupHome()
        defer { home.cleanup() }
        _ = try home.key("UNRELATED1", downloads: true)
        var config = LocalConfiguration.empty
        config.profiles["broken"] = .ascConfig(path: home.root.appendingPathComponent("missing.json").path)
        let log = GoalProbeLog()
        do {
            _ = try await home.run(config, goal: .configure, log: log)
            Issue.record("Unreadable configured profiles were treated as absent")
        } catch let error as OpsError {
            #expect(error.code == .configurationError)
        }
        #expect(log.reads.isEmpty)
    }

    @Test("explicit key paths limit discovery and do not replace the selected identity", arguments: [false, true])
    func explicitAddition(fromAnswer: Bool) async throws {
        let home = try GoalSetupHome()
        defer { home.cleanup() }
        let key = try home.key("ADDEDKEY01")
        _ = try home.key("UNRELATED1", downloads: true)
        let config = home.configuration()
        let log = GoalProbeLog()
        let result = try await home.run(config, goal: .reports, log: log,
            keys: fromAnswer ? [] : [key], answers: fromAnswer ? ["key_path": key] : [:])
        #expect(result.complete && result.configuration.profiles.count == 3)
        #expect(result.configuration.defaultProfile == "release")
        #expect(result.configuration.capabilityProfiles.isEmpty)
        #expect(Set(log.reads.map(\.key)) == ["RELEASEKEY", "ADDEDKEY01"])
        #expect(log.reads.filter { $0.path.hasSuffix("analyticsReportRequests") }.map(\.key) == ["RELEASEKEY"])
    }

    @Test("a moved key awaiting its issuer reports the surviving standard path")
    func movedKeyRetainsPendingPath() async throws {
        let home = try GoalSetupHome()
        defer { home.cleanup() }
        let downloaded = try home.key("ADDEDKEY01", downloads: true)
        let target = home.root.appendingPathComponent(".appstoreconnect/private_keys/AuthKey_ADDEDKEY01.p8").path
        let config = home.configuration()
        let environment = home.environment.merging(["ASC_ISSUER_ID": "00000000-0000-0000-0000-000000000002"]) { _, new in new }
        let log = GoalProbeLog()
        let result = try await ASCOverrides.$environment.withValue(environment) {
            try await KeyProbe.$transport.withValue({ identity in GoalProbeWire(log: log, key: identity.keyID) }) {
                var setup = KeySetup(configuration: config, home: home.root.path, environment: environment,
                    explicitKeys: [downloaded], answers: ["key_ADDEDKEY01": "move"], probe: false,
                    goal: .configure, selectedProfile: nil, project: nil, appID: nil)
                try await setup.run()
                return setup
            }
        }
        #expect(!result.complete && result.questions.map(\.id) == ["issuer_ADDEDKEY01"])
        guard case .object(let report)? = result.keyReports.first else {
            Issue.record("Moved key pending report is missing")
            return
        }
        #expect(report["keyID"] == "ADDEDKEY01" && report["status"] == "needs_answer")
        #expect(report["path"] == .string(target))
        #expect(!FileManager.default.fileExists(atPath: downloaded))
        #expect(FileManager.default.fileExists(atPath: target))
        #expect(result.configuration == config && log.reads.isEmpty)
    }

    @Test("explicitly rediscovering a configured key preserves its profile and path")
    func configuredKeyNotDuplicated() async throws {
        let home = try GoalSetupHome()
        defer { home.cleanup() }
        let alternatePath = try home.key("ANALYTICS1")
        let config = home.configuration()
        let log = GoalProbeLog()
        let result = try await home.run(config, goal: .configure, log: log, keys: [alternatePath])
        #expect(result.complete && result.configuration == config.verified("release"))
        guard case .object(let report)? = result.keyReports.first else {
            Issue.record("Configured key report is missing")
            return
        }
        #expect(report["status"] == "configured")
        #expect(log.reads.map(\.key) == ["RELEASEKEY"])
    }

    @Test("report denial and uncertainty retain the selected route without trying another key", arguments: [401, 403, 429])
    func reportsFailureDoesNotReroute(status: Int) async throws {
        let home = try GoalSetupHome()
        defer { home.cleanup() }
        var config = home.configuration()
        config.capabilityProfiles[.analyticsReports] = "analytics"
        let log = GoalProbeLog()
        let result = try await home.run(config, goal: .reports, log: log, analyticsStatus: status)
        #expect(result.configuration == config.verified("analytics") && result.questions.isEmpty)
        #expect(result.access["analytics"]?.rejected == (status == 401))
        #expect(result.access["analytics"]?.capabilities[.analyticsReports] == (status == 403 ? .denied : .unverified))
        #expect(log.reads.count == 2 && log.reads.allSatisfy { $0.key == "ANALYTICS1" && $0.method == "GET" })
    }

    @Test("network uncertainty does not create a route or replace a default")
    func timeoutKeepsIdentity() async throws {
        let home = try GoalSetupHome()
        defer { home.cleanup() }
        let log = GoalProbeLog()
        let config = home.configuration()
        let result = try await home.run(config, goal: .reports, log: log, timeout: true)
        #expect(result.configuration == config)
        #expect(result.access["release"]?.apps == .unverified && result.access["release"]?.rejected == false)
        #expect(log.reads.count == 1 && log.reads.first?.key == "RELEASEKEY")
    }

    @Test("an app response with a different identity is not verified or used for Analytics")
    func mismatchedAppIsUnknown() async throws {
        let home = try GoalSetupHome()
        defer { home.cleanup() }
        let log = GoalProbeLog()
        let result = try await home.run(home.configuration(), goal: .reports, log: log, returnedApp: "6400000002")
        #expect(result.access["release"]?.apps == .unverified)
        #expect(result.access["release"]?.capabilities.isEmpty == true && log.reads.count == 1)
    }

    @Test("non-report goals refuse Analytics route answers before file actions",
          arguments: [SetupProgress.Goal.configure, .testflight, .appStore],
          ["analytics_reports", "apps_analyticsReportRequests_getToManyRelated"])
    func analyticsRouteRequiresReports(goal: SetupProgress.Goal, capability: String) async throws {
        let home = try GoalSetupHome()
        defer { home.cleanup() }
        let log = GoalProbeLog()
        do {
            _ = try await home.run(home.configuration(), goal: goal, log: log,
                                   answers: ["route_\(capability)": "analytics"])
            Issue.record("An unrelated goal accepted an Analytics route change")
        } catch let error as OpsError {
            #expect(error.code == .usageError)
        }
        #expect(log.reads.isEmpty)
    }
}
