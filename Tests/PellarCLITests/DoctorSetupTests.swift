import CryptoKit
import Foundation
import PellarASC
import PellarCore
import PellarExecution
import Testing
@testable import PellarCLI

private actor SetupDoctorWire: ASCTransporting {
    let status: Int
    private var requests: [ASCRequest] = []
    init(status: Int = 200) { self.status = status }
    func send(_ request: ASCRequest) async throws -> ASCResponse {
        requests.append(request)
        if status != 200 {
            return .init(statusCode: status, body: Data("{\"errors\":[{\"status\":\"\(status)\"}]}".utf8))
        }
        let app = #"{"id":"6400000001","type":"apps","attributes":{"bundleId":"com.example.app","name":"Example"}}"#
        let body = request.path.hasSuffix("analyticsReportRequests") ? #"{"data":[]}"#
            : request.path == "/v1/apps" ? "{\"data\":[\(app)]}" : "{\"data\":\(app)}"
        return .init(statusCode: 200, body: Data(body.utf8))
    }
    func recorded() -> [ASCRequest] { requests }
}

private actor SetupDoctorRunner: CommandRunning {
    private var commands: [CommandSpec] = []
    func run(_ spec: CommandSpec) async -> CommandResult {
        commands.append(spec)
        return .init(standardError: "synthetic unavailable git", exitCode: 1, durationMilliseconds: 1, terminationReason: .exited)
    }
    func count() -> Int { commands.count }
}

private struct SetupDoctorFixture {
    let root: URL
    let registry: URL
    let checkout: URL
    let key: URL
    let credentials: ASCCredentialOptions

    init(symbols: Bool = false) throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("doctor-setup-\(UUID())")
        registry = root.appendingPathComponent("registry")
        checkout = root.appendingPathComponent("checkout")
        key = root.appendingPathComponent("AuthKey_EXAMPLEKEY.p8")
        credentials = try ASCCredentialOptions.parse([
            "--issuer-id", "example-issuer", "--key-id", "EXAMPLEKEY", "--private-key", key.path,
        ])
        for path in [registry, checkout.appendingPathComponent("App.xcodeproj")] {
            try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
        }
        try P256.Signing.PrivateKey().pemRepresentation.write(to: key, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: key.path)
        var descriptor: [String: Any] = [
            "schemaVersion": "pellar/1.0.0", "id": "app", "repository": ["host": "github.com", "path": "example/app"],
            "xcode": ["kind": "project", "path": "App.xcodeproj", "scheme": "App", "configuration": "Release"],
            "expectedBundleIdentifier": "com.example.app", "expectedTeamID": "EXAMPLE123",
            "sourcePolicy": "AGENTS.md", "releaseEnabled": false, "ascAppID": "6400000001",
        ]
        if symbols {
            descriptor["crashSymbols"] = ["provider": "sentry", "organization": "example", "project": "app", "regionURL": "https://us.sentry.io"]
        }
        let path = registry.appendingPathComponent("app.json")
        try JSONSerialization.data(withJSONObject: descriptor).write(to: path)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path)
    }

    var environment: [String: String] {
        ["HOME": root.path, "PELLAR_REGISTRY_DIR": registry.path, "PELLAR_CHECKOUTS_ROOT": root.path]
    }
    func remove() { try? FileManager.default.removeItem(at: root) }

    func inspect(goal: SetupProgress.Goal = .configure, project: String? = "app", app: String? = nil,
                 noProbe: Bool = false, wire: SetupDoctorWire, runner: SetupDoctorRunner) async -> SetupDoctorReport {
        var env = environment
        env["PELLAR_CHECKOUTS_ROOT"] = checkout.deletingLastPathComponent().path
        return await ASCOverrides.$environment.withValue(env) {
            await ASCOverrides.$transport.withValue(wire) {
                await SetupDoctor(goal: goal, project: project, app: app, credentials: credentials,
                                  noProbe: noProbe, runner: runner).inspect()
            }
        }
    }
}

@Suite("Goal-scoped setup doctor")
struct DoctorSetupTests {
    @Test("doctor exposes goal and no-probe controls with configure as its default")
    func parameters() throws {
        let base = try DoctorCommand.parse([])
        #expect(base.goal == "configure" && !base.noProbe)
        let scoped = try DoctorCommand.parse(["--goal", "reports", "--app", "6400000001", "--no-probe"])
        #expect(scoped.goal == "reports" && scoped.noProbe)
        #expect(KnownValueOptions.all.contains("--goal"))
    }

    @Test("regular doctor emits one setup object without legacy completion mirrors")
    func outputShape() async throws {
        let fixture = try SetupDoctorFixture(); defer { fixture.remove() }
        let output = OutputLines(), wire = SetupDoctorWire()
        let code = await ASCOverrides.$environment.withValue(fixture.environment) {
            await ASCOverrides.$transport.withValue(wire) {
                await CLIRunner.run(root: PellarCommand.self, toolName: "pellar",
                    arguments: ["doctor", "--goal", "configure", "--no-probe", "--issuer-id", "example-issuer",
                                "--key-id", "EXAMPLEKEY", "--private-key", fixture.key.path, "--json", "--non-interactive"],
                    channels: OutputChannels(out: output.append, err: { _ in }))
            }
        }
        let envelope = try JSONDecoder().decode(Envelope.self, from: Data(output.text.utf8))
        #expect(code == 0)
        guard case .object(let data)? = envelope.data, case .object(let setup)? = data["setup"] else {
            Issue.record("Missing setup result"); return
        }
        #expect(Set(data.keys) == ["setup"])
        #expect(setup["goal"] == .string("configure") && setup["status"] == .string("unknown"))
        #expect(await wire.recorded().isEmpty)
    }

    @Test("configure is not blocked by release policy or future provider choices")
    func configureScope() async throws {
        let fixture = try SetupDoctorFixture(); defer { fixture.remove() }
        try FileManager.default.moveItem(at: fixture.checkout, to: fixture.root.appendingPathComponent("app"))
        let wire = SetupDoctorWire(), runner = SetupDoctorRunner()
        let report = await fixture.inspect(wire: wire, runner: runner)
        let setup = try report.progress()
        #expect(setup.status == .complete)
        #expect(report.failure == nil)
        #expect(!setup.checks.contains { ["checkout", "release_policy", "crash_symbols_setup", "completion_policy"].contains($0.id) })
        #expect(await runner.count() == 0)
        #expect(setup.identity["appID"]?.provenance == .observed)
        #expect(setup.identity["signingTeamID"]?.provenance == .configured)
        #expect(setup.notValidated.contains("mutation_permissions"))
        #expect(await wire.recorded().allSatisfy { $0.method == "GET" })
        #expect(await wire.recorded().allSatisfy { !$0.path.hasSuffix("analyticsReportRequests") })
        #expect(await wire.recorded().map(\.path) == ["/v1/apps/6400000001"])
    }

    @Test("release goals collect policy and setup blockers without lifting them", arguments: [SetupProgress.Goal.testflight, .appStore])
    func releaseScope(goal: SetupProgress.Goal) async throws {
        let fixture = try SetupDoctorFixture(); defer { fixture.remove() }
        try FileManager.default.moveItem(at: fixture.checkout, to: fixture.root.appendingPathComponent("app"))
        let report = await fixture.inspect(goal: goal, noProbe: true, wire: SetupDoctorWire(), runner: SetupDoctorRunner())
        let setup = try report.progress()
        #expect(setup.status == .blocked)
        for id in ["release_policy", "crash_symbols_setup", "completion_policy"] {
            #expect(setup.checks.contains { $0.id == id && $0.status == .blocked })
        }
        #expect(setup.checks.contains { $0.id == "checkout" && $0.status == .unknown })
        let crashSymbols = try #require(setup.checks.first { $0.id == "crash_symbols_setup" })
        #expect(crashSymbols.summary.contains("--goal \(goal.rawValue) --project app"))
        let target = try ReleaseProjectRegistry.load(id: "app", from: [fixture.registry.path])
        #expect(!target.releaseEnabled)
        do {
            try target.requireCompletionReady(goal: goal)
            Issue.record("Completion should need setup")
        } catch let failure as OpsError {
            #expect(failure.code == .interactionRequired)
            guard case .object(let recovery)? = failure.details?["setup"],
                  case .object(let action)? = recovery["nextAction"] else {
                Issue.record("Missing completion recovery")
                return
            }
            #expect(recovery["goal"] == .string(goal.rawValue))
            #expect(action["command"] == .array([
                "pellar", "projects", "configure", "--section", "completion", "--goal", .string(goal.rawValue), "--project", "app",
            ]))
        }
    }

    @Test("no-probe reads no private key or Apple data and preserves the constraint")
    func noProbe() async throws {
        let fixture = try SetupDoctorFixture(); defer { fixture.remove() }
        try FileManager.default.removeItem(at: fixture.key)
        let wire = SetupDoctorWire(), runner = SetupDoctorRunner()
        let report = await fixture.inspect(project: nil, app: "6400000001", noProbe: true, wire: wire, runner: runner)
        let setup = try report.progress()
        #expect(report.failure == nil && setup.status == .unknown)
        #expect(setup.checks.contains { $0.id == "credential_identity" && $0.status == .pass })
        #expect(setup.identity["appID"]?.provenance == .configured)
        #expect(await wire.recorded().isEmpty)
        #expect(await runner.count() == 0)
        if case .blocked(_, let command) = setup.nextAction { #expect(command?.contains("--no-probe") == true) }
        else { Issue.record("Missing constrained next action") }
    }

    @Test("raw individual offline recovery preserves key kind and exact credential arguments")
    func individualNoProbeRetry() async throws {
        let fixture = try SetupDoctorFixture(); defer { fixture.remove() }
        try FileManager.default.removeItem(at: fixture.key)
        let credentials = try ASCCredentialOptions.parse([
            "--key-kind", "individual", "--key-id", "PERSONAL01", "--private-key", fixture.key.path,
        ])
        let wire = SetupDoctorWire(), runner = SetupDoctorRunner()
        let report = await ASCOverrides.$environment.withValue(fixture.environment) {
            await ASCOverrides.$transport.withValue(wire) {
                await SetupDoctor(goal: .configure, project: nil, app: nil, credentials: credentials,
                    noProbe: true, runner: runner).inspect()
            }
        }
        let setup = try report.progress()
        #expect(report.failure == nil && setup.status == .unknown)
        #expect(setup.identity["keyKind"]?.value == "individual")
        #expect(setup.identity["issuerID"] == nil)
        #expect(setup.checks.contains { $0.id == "credential_identity" && $0.status == .pass })
        #expect(setup.checks.contains { $0.id == "credentials" && $0.status == .unknown })
        #expect(!setup.checks.contains { $0.id == "jwt" && $0.status == .pass })
        #expect(await wire.recorded().isEmpty)
        #expect(await runner.count() == 0)
        guard case .blocked(_, let command) = setup.nextAction else {
            Issue.record("Missing constrained individual retry action"); return
        }
        #expect(command == ["pellar", "doctor", "--goal", "configure", "--key-kind", "individual",
            "--key-id", "PERSONAL01", "--private-key", fixture.key.path, "--no-probe"])
    }

    @Test("no credentials at all sends setup to init instead of rerunning doctor", arguments: [SetupProgress.Goal.configure, .reports])
    func missingCredentialsPointToInit(goal: SetupProgress.Goal) async throws {
        let fixture = try SetupDoctorFixture(); defer { fixture.remove() }
        let wire = SetupDoctorWire(), runner = SetupDoctorRunner()
        let report = await ASCOverrides.$environment.withValue(["HOME": fixture.root.path]) {
            await ASCOverrides.$transport.withValue(wire) {
                await SetupDoctor(goal: goal, project: nil, app: "6400000001", credentials: try! ASCCredentialOptions.parse([]),
                    noProbe: true, runner: runner).inspect()
            }
        }
        let setup = try report.progress()
        #expect(report.failure?.message.contains("Run pellar init") == true)
        guard case .blocked(_, let command) = setup.nextAction else { Issue.record("Missing init action"); return }
        #expect(command == ["pellar", "init", "--goal", goal.rawValue] + (goal == .reports ? ["--app", "6400000001"] : [])
            + ["--no-probe", "--json", "--non-interactive"])
        #expect(await wire.recorded().isEmpty)
    }

    @Test("a team key outside the standard folder missing only its issuer keeps the key in the init repair")
    func missingIssuerKeepsNamedKey() async throws {
        let fixture = try SetupDoctorFixture(); defer { fixture.remove() }
        let elsewhere = fixture.root.appendingPathComponent("vault", isDirectory: true)
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        let key = elsewhere.appendingPathComponent("AuthKey_TEAMKEY001.p8")
        try Data("synthetic".utf8).write(to: key)
        let renamed = elsewhere.appendingPathComponent("team.p8")
        try Data("synthetic".utf8).write(to: renamed)
        for (path, kept) in [(key.path, true), (renamed.path, false)] {
            let report = await ASCOverrides.$environment.withValue(["HOME": fixture.root.path]) {
                await SetupDoctor(goal: .configure, project: nil, app: nil,
                    credentials: try! ASCCredentialOptions.parse(["--key-kind", "team", "--key-id", "TEAMKEY001", "--private-key", path]),
                    noProbe: true, runner: SetupDoctorRunner()).inspect()
            }
            #expect(report.failure?.message.contains("Missing issuerId") == true)
            guard case .blocked(_, let command) = try report.progress().nextAction else { Issue.record("Missing init action"); return }
            #expect(command == ["pellar", "init", "--goal", "configure"] + (kept ? ["--key", path] : [])
                + ["--no-probe", "--json", "--non-interactive"])
        }
    }

    @Test("reports-only verification needs no Xcode registry and proves reads only")
    func reportsOnly() async throws {
        let fixture = try SetupDoctorFixture(); defer { fixture.remove() }
        try FileManager.default.removeItem(at: fixture.registry)
        let wire = SetupDoctorWire(), runner = SetupDoctorRunner()
        let report = await fixture.inspect(goal: .reports, project: nil, app: "6400000001", wire: wire, runner: runner)
        let setup = try report.progress()
        #expect(setup.status == .complete && report.failure == nil)
        #expect(setup.identity["scheme"] == nil && setup.identity["signingTeamID"] == nil)
        #expect(setup.checks.contains { $0.id == "analytics_access" && $0.status == .pass })
        #expect(setup.notValidated.contains("analytics_report_request_creation"))
        #expect(await runner.count() == 0)
        #expect(await wire.recorded().allSatisfy { $0.method == "GET" })
        #expect(await wire.recorded().allSatisfy { $0.path != "/v1/apps" })
    }

    @Test("reports without an exact app never probes a global app list")
    func missingReportsApp() async throws {
        let fixture = try SetupDoctorFixture(); defer { fixture.remove() }
        let wire = SetupDoctorWire()
        let report = await fixture.inspect(goal: .reports, project: nil, wire: wire, runner: SetupDoctorRunner())
        #expect(try report.progress().status == .blocked)
        #expect(await wire.recorded().isEmpty)
    }

    @Test("release no-probe leaves required Keychain presence unknown")
    func keychainPresenceConstraint() async throws {
        let fixture = try SetupDoctorFixture(symbols: true); defer { fixture.remove() }
        try FileManager.default.moveItem(at: fixture.checkout, to: fixture.root.appendingPathComponent("app"))
        let report = await KeychainPresence.$override.withValue({ _, _ in
            Issue.record("Keychain must not be queried under --no-probe")
            return false
        }) {
            await fixture.inspect(goal: .testflight, noProbe: true, wire: SetupDoctorWire(), runner: SetupDoctorRunner())
        }
        #expect(report.checks.contains { $0.id == "keychain_crash_symbols" && $0.status == .unknown })
    }

    @Test("reports selects its exact configured operation route without probing other profiles")
    func exactReportsRoute() async throws {
        let fixture = try SetupDoctorFixture(); defer { fixture.remove() }
        let config = fixture.root.appendingPathComponent(".config/pellar/config.json")
        try FileManager.default.createDirectory(at: config.deletingLastPathComponent(), withIntermediateDirectories: true)
        let fields: [String: Any] = [
            "schemaVersion": "pellar/1.0.0",
            "profiles": [
                "fallback": ["identity": ["kind": "team", "issuerID": "fallback-team", "keyID": "FALLBACK"], "privateKeyPath": "/synthetic/not-opened.p8"],
                "exact": ["identity": ["kind": "team", "issuerID": "exact-team", "keyID": "EXACTKEY"], "privateKeyPath": "/synthetic/not-opened.p8"],
            ],
            "defaultProfile": "fallback", "capabilityProfiles": ["apps_analyticsReportRequests_getToManyRelated": "exact"],
        ]
        try JSONSerialization.data(withJSONObject: fields).write(to: config)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: config.path)
        let wire = SetupDoctorWire()
        let credentials = try ASCCredentialOptions.parse([])
        let report = await ASCOverrides.$environment.withValue(fixture.environment) {
            await ASCOverrides.$transport.withValue(wire) {
                await SetupDoctor(goal: .reports, project: nil, app: "6400000001", credentials: credentials, noProbe: true).inspect()
            }
        }
        #expect(report.identity["keyID"]?.value == "EXACTKEY")
        #expect(report.identity["profile"]?.value == "exact")
        #expect(report.failure == nil)
        #expect(await wire.recorded().isEmpty)
    }

    @Test("remote denial and unavailable reads retain classification and complete setup checks", arguments: [401, 403, 429, 503])
    func remoteFailure(status: Int) async throws {
        let fixture = try SetupDoctorFixture(); defer { fixture.remove() }
        let report = await fixture.inspect(project: nil, app: "6400000001", wire: SetupDoctorWire(status: status), runner: SetupDoctorRunner())
        let setup = try report.progress()
        #expect(setup.status == (status == 401 || status == 403 ? .blocked : .unknown))
        #expect(setup.checks.contains { $0.id == "asc_app" && $0.status == .unknown })
        let error = #expect(throws: OpsError.self) { try report.emit() }
        #expect(error?.code == report.failure?.code)
        #expect(error?.details?["setup"] == setup.json)
        #expect(error?.details?["checks"] == nil && error?.details?["availableOperations"] == nil)
    }

    @Test("a conflicting explicit app cannot replace the configured project identity")
    func conflictingApp() async throws {
        let fixture = try SetupDoctorFixture(); defer { fixture.remove() }
        let wire = SetupDoctorWire()
        let report = await fixture.inspect(app: "6400000002", noProbe: true, wire: wire, runner: SetupDoctorRunner())
        #expect(try report.progress().status == .blocked)
        #expect(report.checks.contains { $0.id == "asc_app" && $0.status == .blocked })
        #expect(await wire.recorded().isEmpty)
    }
}
