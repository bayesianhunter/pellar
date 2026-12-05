import PellarASC
import PellarCore
import PellarExecution
@testable import PellarCLI
import Foundation
import Testing

@Suite("Pellar project registry and high-level safety")
struct AppReleaseProjectRegistryTests {
    @Test func bundledLocalConfigurationExamplesLoad() throws {
        let examples = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Examples")
        let files = try FileManager.default.contentsOfDirectory(at: examples, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasSuffix("config.json") }
        #expect(!files.isEmpty)
        for file in files {
            let config = try LocalConfiguration.decode(Data(contentsOf: file))
            let selected = try #require(config.defaultProfile)
            #expect(config.profiles[selected] != nil)
        }
    }

    @Test func bundledProjectExampleLoadsWithReleaseOnHold() throws {
        let examples = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Examples/projects")
        let project = try ReleaseProjectRegistry.load(id: "sample-app", from: examples.path)
        #expect(project.repository == (try RepositoryIdentity(host: "github.com", path: "example-owner/sample-app")))
        #expect(!project.releaseEnabled)
    }

    @Test func checkoutSymlinkResolvesToGitWorktreeRoot() async throws {
        let directory = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let checkout = directory.appendingPathComponent("checkout")
        let link = directory.appendingPathComponent("checkout-link")
        try FileManager.default.createDirectory(at: checkout, withIntermediateDirectories: true)
        let runner = SwiftSubprocessCommandRunner()
        for arguments in [["init"], ["remote", "add", "origin", "https://github.com/example-owner/sample-journal.git"],
                          ["-c", "user.name=Synthetic", "-c", "user.email=synthetic@example.com", "-c", "commit.gpgsign=false", "commit", "--allow-empty", "-m", "fixture"]] {
            let result = await runner.run(try CommandSpec(executable: .absolutePath("/usr/bin/git"),
                arguments: arguments, environment: ["HOME": directory.path], workingDirectory: checkout.path))
            #expect(result.exitCode == 0)
        }
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: checkout)
        let project = try ReleaseProjectRegistry.load(id: "sample-journal", from: directory.path)
        let direct = try await ReleaseProjectRegistry.verifyCheckout(project: project, checkout: checkout.path, runner: runner)
        let aliased = try await ReleaseProjectRegistry.verifyCheckout(project: project, checkout: link.path, runner: runner)
        #expect(aliased == direct)
    }

    @Test("a project bound to an SSH alias host names the rebinding, and editing repository.host recovers it")
    func aliasBoundProjectRebinds() async throws {
        let directory = try fixture(host: "github.com-work")
        defer { try? FileManager.default.removeItem(at: directory) }
        let checkout = directory.appendingPathComponent("checkout")
        try FileManager.default.createDirectory(at: checkout, withIntermediateDirectories: true)
        let runner = SwiftSubprocessCommandRunner()
        for arguments in [["init"], ["remote", "add", "origin", "git@github.com:example-owner/sample-journal.git"],
                          ["-c", "user.name=Synthetic", "-c", "user.email=synthetic@example.com", "-c", "commit.gpgsign=false", "commit", "--allow-empty", "-m", "fixture"]] {
            let result = await runner.run(try CommandSpec(executable: .absolutePath("/usr/bin/git"),
                arguments: arguments, environment: ["HOME": directory.path], workingDirectory: checkout.path))
            #expect(result.exitCode == 0)
        }
        let bound = try ReleaseProjectRegistry.load(id: "sample-journal", from: directory.path)
        await #expect {
            _ = try await ReleaseProjectRegistry.verifyCheckout(project: bound, checkout: checkout.path, runner: runner)
        } throws: { error in
            let message = (error as? OpsError)?.message ?? ""
            return message.contains("alias host github.com-work") && message.contains("probably github.com")
                && message.contains("`repository.host`") && message.contains("sample-journal.json")
        }
        let file = directory.appendingPathComponent("sample-journal.json")
        try String(contentsOf: file, encoding: .utf8).replacingOccurrences(of: "github.com-work", with: "github.com")
            .write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        let rebound = try ReleaseProjectRegistry.load(id: "sample-journal", from: directory.path)
        _ = try await ReleaseProjectRegistry.verifyCheckout(project: rebound, checkout: checkout.path, runner: runner)
    }

    @Test("an HTTPS project whose host has a hyphenated final label verifies normally")
    func hyphenatedHTTPSHostVerifies() async throws {
        let directory = try fixture(host: "git.example.corp-internal")
        defer { try? FileManager.default.removeItem(at: directory) }
        let checkout = directory.appendingPathComponent("checkout")
        try FileManager.default.createDirectory(at: checkout, withIntermediateDirectories: true)
        let runner = SwiftSubprocessCommandRunner()
        for arguments in [["init"], ["remote", "add", "origin", "https://git.example.corp-internal/example-owner/sample-journal.git"],
                          ["-c", "user.name=Synthetic", "-c", "user.email=synthetic@example.com", "-c", "commit.gpgsign=false", "commit", "--allow-empty", "-m", "fixture"]] {
            let result = await runner.run(try CommandSpec(executable: .absolutePath("/usr/bin/git"),
                arguments: arguments, environment: ["HOME": directory.path], workingDirectory: checkout.path))
            #expect(result.exitCode == 0)
        }
        let project = try ReleaseProjectRegistry.load(id: "sample-journal", from: directory.path)
        _ = try await ReleaseProjectRegistry.verifyCheckout(project: project, checkout: checkout.path, runner: runner)
    }

    enum RegistryFailure: CaseIterable {
        case invalidEnvironmentPath, missingEnvironmentDirectory, missingConfiguredDirectory
        case notADirectory, invalidConfiguration, invalidDescriptor
    }

    @Test("release holds fail closed for every configured registry", arguments: RegistryFailure.allCases)
    func releaseHoldRequiresReadableRegistry(_ failure: RegistryFailure) throws {
        let directory = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let config = directory.appendingPathComponent("config")
        var configuration = LocalConfiguration.empty
        configuration.registryDirectories = [directory.path]
        var environment = ["HOME": directory.path, "PELLAR_CONFIG": config.path]
        switch failure {
        case .invalidEnvironmentPath:
            environment["PELLAR_REGISTRY_DIR"] = directory.path + "/."
        case .missingEnvironmentDirectory:
            environment["PELLAR_REGISTRY_DIR"] = directory.appendingPathComponent("missing").path
        case .missingConfiguredDirectory:
            configuration.registryDirectories = [directory.appendingPathComponent("missing").path]
        case .notADirectory:
            let file = directory.appendingPathComponent("ordinary-file")
            try Data().write(to: file)
            environment["PELLAR_REGISTRY_DIR"] = file.path
        case .invalidConfiguration:
            break
        case .invalidDescriptor:
            try Data("{".utf8).write(to: directory.appendingPathComponent("broken.json"))
        }
        try SecureLocalFile.writePrivate(CanonicalJSON.data(for: configuration.jsonValue), to: config.path)
        if failure == .invalidConfiguration { try Data("{".utf8).write(to: config) }
        ASCOverrides.$environment.withValue(environment) {
            let error = #expect(throws: OpsError.self) {
                _ = try ReleaseProjectRegistry.releaseHold(bundleIdentifier: "com.example.SampleJournal")
            }
            #expect(error?.code == .configurationError)
        }
    }

    enum RegistryReader: CaseIterable { case list, lookup, inventory, binding, productReview, initLookup }

    @Test("every reader refuses a configured registry directory that does not exist, naming it", arguments: RegistryReader.allCases)
    func missingRegistryDirectoryIsNamed(_ reader: RegistryReader) throws {
        let directory = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let missing = directory.appendingPathComponent("not-yet").path
        let environment = ["HOME": directory.path, "PELLAR_CONFIG": directory.appendingPathComponent("config").path,
                           "PELLAR_REGISTRY_DIR": missing]
        ASCOverrides.$environment.withValue(environment) {
            let error = #expect(throws: OpsError.self) {
                switch reader {
                case .list: _ = try ReleaseProjectRegistry.list(in: ReleaseProjectRegistry.searchDirectories(nil))
                case .lookup: _ = try ReleaseProjectRegistry.load(id: "sample-journal", from: ReleaseProjectRegistry.directories(nil))
                case .inventory: _ = try ReleaseProjectRegistry.releaseHold(bundleIdentifier: "com.example.SampleJournal")
                case .binding: _ = try ReleaseProjectRegistry.project(bundleIdentifier: "com.example.SampleJournal")
                case .productReview:
                    _ = try ProductReviewPolicy.resolve(projectID: nil, registryDirectory: nil, appID: "1", bundleID: nil, requiresSubmission: true)
                case .initLookup:
                    _ = try InitMachineSetup.registeredProject("sample-journal", configuration: .empty, directory: nil, environment: environment)
                }
            }
            #expect(error?.code == .configurationError && error?.message.contains(missing + " does not exist") == true)
        }
    }

    @Test("a project absent from existing directories is reported as not registered, and only init tolerates a new explicit directory")
    func unregisteredProject() throws {
        let directory = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(throws: OpsError(code: .configurationError, message: "Project other is not registered in \(directory.path).",
                                 details: ["registryDirectories": [.string(directory.path)]])) {
            try ReleaseProjectRegistry.load(id: "other", from: [directory.path])
        }
        let created = directory.appendingPathComponent("created-by-init").path
        #expect(try InitMachineSetup.registeredProject("sample-journal", configuration: .empty, directory: created, environment: ["HOME": directory.path]) == nil)
        #expect(try InitMachineSetup.registeredProject("sample-journal", configuration: .empty, directory: directory.path, environment: ["HOME": directory.path])?.directory == directory.path)
    }

    @Test("no registry is distinct from an inaccessible configured registry", arguments: [false, true])
    func releaseHoldAllowsUnconfiguredRegistry(_ configExists: Bool) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let config = directory.appendingPathComponent("config")
        if configExists { try SecureLocalFile.writePrivate(CanonicalJSON.data(for: LocalConfiguration.empty.jsonValue), to: config.path) }
        let held = try ASCOverrides.$environment.withValue(["HOME": directory.path, "PELLAR_CONFIG": config.path]) {
            try ReleaseProjectRegistry.releaseHold(bundleIdentifier: "com.example.SampleJournal")
        }
        #expect(held == nil)
    }

    @Test("project Xcode overrides remain typed policy and expose no configuration content")
    func registeredXcodeOverrides() throws {
        let directory = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("sample-journal.json")
        var object = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        var xcode = try #require(object["xcode"] as? [String: Any])
        xcode["buildOverrides"] = [
            "derivedDataPath": "build/DerivedData",
            "clonedSourcePackagesDirPath": "build/SourcePackages",
            "packageCachePath": "build/PackageCache",
            "configurationFile": ["path": "build/Config/TestFlight.xcconfig", "sha256": String(repeating: "a", count: 64)],
        ] as [String: Any]
        object["xcode"] = xcode
        try JSONSerialization.data(withJSONObject: object).write(to: file)
        let project = try ReleaseProjectRegistry.load(id: "sample-journal", from: directory.path)
        #expect(project.xcode.buildOverrides?.derivedDataPath == "build/DerivedData")
        #expect(project.xcode.buildOverrides?.clonedSourcePackagesDirPath == "build/SourcePackages")
        let output = try #require(JSONSerialization.jsonObject(
            with: JSONEncoder().encode(try ReleaseProjectRegistry.json(project))) as? [String: Any])
        let encodedXcode = try #require(output["xcode"] as? [String: Any])
        let overrides = try #require(encodedXcode["buildOverrides"] as? [String: Any])
        #expect(overrides["clonedSourcePackagesDirPath"] as? String == "build/SourcePackages")
        #expect(project.xcode.buildOverrides?.packageCachePath == "build/PackageCache")
        #expect(overrides["packageCachePath"] as? String == "build/PackageCache")
        #expect(project.xcode.buildOverrides?.configurationFile?.path == "build/Config/TestFlight.xcconfig")
    }

    private func fixture(host: String = "github.com") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("pellar-projects-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let text = """
        {
          "schemaVersion": "pellar/1.0.0",
          "id": "sample-journal",
          "repository": {"host":"\(host)","path":"example-owner/sample-journal"},
          "xcode": {"kind":"project","path":"SampleJournal.xcodeproj",
                     "scheme":"SampleJournal","configuration":"Release"},
          "expectedBundleIdentifier": "com.example.SampleJournal",
          "expectedTeamID": "EXAMPLE123",
          "sourcePolicy": "AGENTS.md",
          "releaseEnabled": false
        }
        """
        let file = dir.appendingPathComponent("sample-journal.json")
        try text.write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600], ofItemAtPath: file.path)
        return dir
    }

    @Test("loads one typed disabled project without credentials")
    func canDiscoverProject() throws {
        let directory = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let app = try ReleaseProjectRegistry.load(id: "sample-journal", from: directory.path)
        #expect(app.xcode.kind == .project)
        #expect(app.xcode.path == "SampleJournal.xcodeproj")
        #expect(app.releaseEnabled == false)
        #expect(app.expectedTeamID == "EXAMPLE123")
        #expect(try ReleaseProjectRegistry.list(in: directory.path).map(\.id) == ["sample-journal"])
    }

    private func setContainerPath(_ path: String, in directory: URL) throws {
        let file = directory.appendingPathComponent("sample-journal.json")
        var object = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        var xcode = try #require(object["xcode"] as? [String: Any])
        xcode["path"] = path
        object["xcode"] = xcode
        try JSONSerialization.data(withJSONObject: object).write(to: file)
    }

    @Test("registry accepts a normalized relative nested Xcode container")
    func nestedContainerPath() throws {
        let directory = try fixture(); defer { try? FileManager.default.removeItem(at: directory) }
        let checkout = directory.appendingPathComponent("checkout")
        let path = "Apps/iOS/SampleJournal.xcodeproj"
        try FileManager.default.createDirectory(at: checkout.appendingPathComponent(path), withIntermediateDirectories: true)
        try setContainerPath(path, in: directory)
        let project = try ReleaseProjectRegistry.load(id: "sample-journal", from: directory.path)
        #expect(project.xcode.path == path && !project.releaseEnabled)
        #expect(try project.container(in: checkout.path).path == checkout.appendingPathComponent(path).path)
    }

    @Test("registry rejects absolute, traversing and unnormalized container paths", arguments: [
        "/SampleJournal.xcodeproj", "../SampleJournal.xcodeproj", "./SampleJournal.xcodeproj",
        "Apps/../SampleJournal.xcodeproj", "Apps/./SampleJournal.xcodeproj", "Apps//SampleJournal.xcodeproj",
        "Apps/SampleJournal.xcodeproj/", "",
    ])
    func rejectsUnnormalizedContainerPath(path: String) throws {
        let directory = try fixture(); defer { try? FileManager.default.removeItem(at: directory) }
        try setContainerPath(path, in: directory)
        #expect(throws: OpsError.self) { try ReleaseProjectRegistry.load(id: "sample-journal", from: directory.path) }
    }

    @Test("a nested container cannot escape through a symlinked parent with a matching path prefix")
    func rejectsNestedSymlinkEscape() throws {
        let directory = try fixture(); defer { try? FileManager.default.removeItem(at: directory) }
        let checkout = directory.appendingPathComponent("checkout")
        let sibling = directory.appendingPathComponent("checkout-other")
        try FileManager.default.createDirectory(at: checkout, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sibling.appendingPathComponent("SampleJournal.xcodeproj"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: checkout.appendingPathComponent("Apps"), withDestinationURL: sibling)
        try setContainerPath("Apps/SampleJournal.xcodeproj", in: directory)
        let project = try ReleaseProjectRegistry.load(id: "sample-journal", from: directory.path)
        #expect(throws: OpsError.self) { try project.container(in: checkout.path) }
    }

    @Test("a contained parent alias is safe but the Xcode container itself must not be a symlink")
    func containedParentAndContainerAliases() throws {
        let directory = try fixture(); defer { try? FileManager.default.removeItem(at: directory) }
        let checkout = directory.appendingPathComponent("checkout")
        let actual = checkout.appendingPathComponent("Sources/SampleJournal.xcodeproj")
        try FileManager.default.createDirectory(at: actual, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: checkout.appendingPathComponent("Apps"),
                                                   withDestinationURL: actual.deletingLastPathComponent())
        try setContainerPath("Apps/SampleJournal.xcodeproj", in: directory)
        let project = try ReleaseProjectRegistry.load(id: "sample-journal", from: directory.path)
        #expect(try project.container(in: checkout.path).path == checkout.appendingPathComponent(project.xcode.path).path)
        try FileManager.default.createSymbolicLink(at: checkout.appendingPathComponent("Alias.xcodeproj"), withDestinationURL: actual)
        try setContainerPath("Alias.xcodeproj", in: directory)
        let aliased = try ReleaseProjectRegistry.load(id: "sample-journal", from: directory.path)
        #expect(throws: OpsError.self) { try aliased.container(in: checkout.path) }
    }

    private func writeCrashSymbols(_ gate: [String: Any], in directory: URL) throws {
        let file = directory.appendingPathComponent("sample-journal.json")
        var object = try #require(
            JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        object["crashSymbols"] = gate
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
            .write(to: file, options: .atomic)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    @Test("a crash-symbol requirement loads and names its Keychain service")
    func loadsCrashSymbols() throws {
        let directory = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(try ReleaseProjectRegistry.load(id: "sample-journal", from: directory.path).crashSymbols == nil)
        try writeCrashSymbols([
            "provider": "sentry", "organization": "example-org",
            "project": "sample-ios", "regionURL": "https://us.sentry.io",
        ], in: directory)
        let app = try ReleaseProjectRegistry.load(id: "sample-journal", from: directory.path)
        let gate = try #require(app.crashSymbols)
        #expect(gate.projectReference == "example-org/sample-ios")
        #expect(gate.keychainService == "com.pellar.sentry.example-org")
    }

    @Test("a crash-symbol requirement with a non-Sentry host is rejected")
    func rejectsInvalidCrashSymbols() throws {
        let directory = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        try writeCrashSymbols([
            "provider": "sentry", "organization": "example-org",
            "project": "sample-ios", "regionURL": "https://sentry.example.com",
        ], in: directory)
        #expect(throws: (any Error).self) {
            try ReleaseProjectRegistry.load(id: "sample-journal", from: directory.path)
        }
    }

    @Test("missing Developer Team cannot silently weaken target identity")
    func requiresExplicitTeam() throws {
        let directory = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("sample-journal.json")
        let json = try Data(contentsOf: file)
        var object = try #require(JSONSerialization.jsonObject(with: json) as? [String: Any])
        #expect(object.removeValue(forKey: "expectedTeamID") != nil)
        let missingTeam = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        #expect(!String(decoding: missingTeam, as: UTF8.self).contains("expectedTeamID"))
        try missingTeam.write(to: file, options: .atomic)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600], ofItemAtPath: file.path)
        #expect(throws: OpsError.self) {
            try ReleaseProjectRegistry.load(id: "sample-journal", from: directory.path)
        }
    }

    @Test("an app with no eligible groups cannot prepare a TestFlight delivery")
    func testFlightRequiresAudience() throws {
        let groups = try PlanScaffoldSupport.resolveGroups(
            candidates: [], requested: [], betaReviewSubmitted: false)
        #expect {
            try ReleaseIntentCommand.validateDeliveryAudience(
                channel: "testflight", groupIDs: groups.map(\.id))
        } throws: { error in
            guard let ops = error as? OpsError else { return false }
            return ops.code == .configurationError && ops.message.contains("TestFlight audience")
        }
        try ReleaseIntentCommand.validateDeliveryAudience(channel: "testflight", groupIDs: ["internal"])
        try ReleaseIntentCommand.validateDeliveryAudience(channel: "app-store", groupIDs: [])
    }

    @Test("git origin comparison rejects another app and other hosts")
    func refusesWrongRepository() {
        #expect(ReleaseProjectRegistry.matchesRemote(
            "git@github.com:example-owner/sample-journal.git",
            expectedRepository: try! RepositoryIdentity(host: "github.com", path: "example-owner/sample-journal")))
        #expect(ReleaseProjectRegistry.matchesRemote(
            "https://github.com/example-owner/sample-journal",
            expectedRepository: try! RepositoryIdentity(host: "github.com", path: "example-owner/sample-journal")))
        #expect(!ReleaseProjectRegistry.matchesRemote(
            "git@github.com:example-owner/other-app-ios.git",
            expectedRepository: try! RepositoryIdentity(host: "github.com", path: "example-owner/sample-journal")))
        #expect(!ReleaseProjectRegistry.matchesRemote(
            "https://github.com.attacker.invalid/example-owner/sample-journal",
            expectedRepository: try! RepositoryIdentity(host: "github.com", path: "example-owner/sample-journal")))
    }

    @Test("path traversal and unregistered IDs cannot open an arbitrary file")
    func refusesTraversal() throws {
        let directory = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(throws: OpsError.self) {
            try ReleaseProjectRegistry.load(id: "../sample", from: directory.path)
        }
        #expect(throws: OpsError.self) {
            try ReleaseProjectRegistry.load(id: "missing", from: directory.path)
        }
    }

    @Test("commands are discoverable at the root")
    func rootCommandsPresent() {
        let commands = Set(PellarCommand.configuration.subcommands
            .map { $0.configuration.commandName })
        #expect(commands.contains("projects"))
        #expect(commands.contains("release"))
    }

    @Test("inappropriate plan identity fails before any adapter")
    func mismatchedPlanIdentity() throws {
        let directory = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let target = try ReleaseProjectRegistry.load(id: "sample-journal", from: directory.path)
        let wrong = XcodeIdentity(
            productName: "Other", teamID: "EXAMPLE123",
            marketingVersion: "0.5.0", bundleIdentifier: "com.example.Other"
        )
        #expect(throws: OpsError.self) {
            try ReleaseIntentCommand.validateXcodeIdentity(wrong, target: target)
        }
        let wrongTeam = XcodeIdentity(
            productName: "SampleJournal", teamID: "WRONGTEAM1",
            marketingVersion: "0.5.0", bundleIdentifier: "com.example.SampleJournal"
        )
        #expect(throws: OpsError.self) {
            try ReleaseIntentCommand.validateXcodeIdentity(wrongTeam, target: target)
        }
    }
}
