import Foundation
import PellarASC
@testable import PellarCLI
import PellarCore
import PellarExecution
import Testing

private actor InitDiscoveryRunner: CommandRunning {
    var specs: [CommandSpec] = []
    let invalidSchemes: Set<String>
    let teamlessSchemes: Set<String>
    let firstFailure: CommandResult?
    init(invalidSchemes: Set<String> = [], teamlessSchemes: Set<String> = [], firstFailure: CommandResult? = nil) {
        self.invalidSchemes = invalidSchemes
        self.teamlessSchemes = teamlessSchemes
        self.firstFailure = firstFailure
    }
    func run(_ spec: CommandSpec) async -> CommandResult {
        specs.append(spec)
        if specs.count == 1, let firstFailure { return firstFailure }
        guard spec.arguments.contains("-showBuildSettings"),
              let index = spec.arguments.firstIndex(of: "-scheme") else {
            Issue.record("Unexpected command during candidate discovery")
            return .init(exitCode: 1, durationMilliseconds: 0, terminationReason: .exited)
        }
        let scheme = spec.arguments[index + 1]
        let version = invalidSchemes.contains(scheme) ? "" : "1.2"
        let team = teamlessSchemes.contains(scheme) ? "" : "ABCDEFGHIJ"
        let body = """
            [{"buildSettings":{"WRAPPER_EXTENSION":"app","PRODUCT_NAME":"Application",
            "DEVELOPMENT_TEAM":"\(team)","MARKETING_VERSION":"\(version)",
            "PRODUCT_BUNDLE_IDENTIFIER":"com.example.application"}}]
            """
        return .init(standardOutput: body, exitCode: 0, durationMilliseconds: 0, terminationReason: .exited)
    }
}

private struct InitDiscoveryDirectory {
    let root: URL
    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("pellar-init-discovery-\(UUID())").standardizedFileURL
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    func write(_ path: String, _ text: String) throws {
        let file = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
    }
    func scheme(_ container: String, _ name: String, configuration: String = "Release", shared: Bool = true,
                archives: Bool = true) throws {
        try write("\(container)/\(shared ? "xcshareddata" : "xcuserdata/person.xcuserdatad")/xcschemes/\(name).xcscheme", """
            <Scheme><BuildAction><BuildActionEntries><BuildActionEntry buildForArchiving="\(archives ? "YES" : "NO")"/>
            </BuildActionEntries></BuildAction><ArchiveAction buildConfiguration="\(configuration)"/></Scheme>
            """)
    }
    func scan(_ runner: InitDiscoveryRunner = .init()) async throws -> InitProjectDiscovery {
        try await .scan(checkout: root.path, runner: runner, buildProcesses: { .init(processes: []) })
    }
    func cleanup() { try? FileManager.default.removeItem(at: root) }
}

@Suite("Init shared Xcode candidate discovery")
struct InitProjectDiscoveryTests {
    @Test("a shared scheme and its archive configuration replace filename guessing")
    func realSharedScheme() async throws {
        let directory = try InitDiscoveryDirectory(); defer { directory.cleanup() }
        try directory.scheme("Container.With.Dots.xcodeproj", "Shipping Application", configuration: "AppStore")
        let runner = InitDiscoveryRunner()
        let discovery = try await directory.scan(runner)
        let selected = try #require(try discovery.select(answer: nil))
        #expect(selected.path == "Container.With.Dots.xcodeproj")
        #expect(selected.scheme == "Shipping Application" && selected.configuration == "AppStore")
        #expect(selected.identity.bundleIdentifier == "com.example.application")
        let arguments = try #require(await runner.specs.first?.arguments)
        #expect(arguments.contains("Shipping Application") && arguments.contains("AppStore"))
        #expect(!arguments.contains("archive"))
    }

    @Test("multiple verified candidates require a stable explicit answer")
    func ambiguousCandidates() async throws {
        let directory = try InitDiscoveryDirectory(); defer { directory.cleanup() }
        try directory.scheme("One.xcodeproj", "Shipping")
        try directory.scheme("Two.xcodeproj", "Shipping")
        let discovery = try await directory.scan()
        #expect(try discovery.select(answer: nil) == nil)
        #expect(discovery.question.id == "xcode_candidate")
        #expect(discovery.question.options?.count == 2)
        let answer = try #require(discovery.candidates.last?.answer)
        #expect(try discovery.select(answer: answer)?.path == "Two.xcodeproj")
        #expect(try await directory.scan().question.options == discovery.question.options)
        #expect(throws: OpsError.self) { try discovery.select(answer: "first") }
    }

    @Test("private schemes and schemes disabled for archiving are not probed")
    func ignoresUnsharedAndNonArchiveSchemes() async throws {
        let directory = try InitDiscoveryDirectory(); defer { directory.cleanup() }
        try directory.scheme("App.xcodeproj", "Personal", shared: false)
        try directory.scheme("App.xcodeproj", "Testing", archives: false)
        let runner = InitDiscoveryRunner()
        let discovery = try await directory.scan(runner)
        #expect(discovery.candidates.isEmpty)
        #expect(await runner.specs.isEmpty)
        #expect(throws: OpsError.self) { try discovery.select(answer: nil) }
    }

    @Test("a missing release build setting is reported and the scheme cannot be selected")
    func invalidIdentity() async throws {
        let directory = try InitDiscoveryDirectory(); defer { directory.cleanup() }
        try directory.scheme("App.xcodeproj", "NoVersion")
        try directory.scheme("App.xcodeproj", "Shipping")
        let discovery = try await directory.scan(.init(invalidSchemes: ["NoVersion"]))
        #expect(discovery.candidates.map(\.scheme) == ["Shipping"])
        #expect(discovery.rejected == ["App.xcodeproj: NoVersion [Release]: xcodebuild did not report MARKETING_VERSION for this scheme, and its Info.plist has no CFBundleShortVersionString."])
        #expect(try discovery.select(answer: nil)?.scheme == "Shipping")
    }

    @Test("with every candidate rejected, the error leads with the first reason, its fix and the count")
    func rejectionHeadline() async throws {
        let directory = try InitDiscoveryDirectory(); defer { directory.cleanup() }
        try directory.scheme("App.xcodeproj", "App")
        try directory.scheme("App.xcodeproj", "Other")
        let discovery = try await directory.scan(.init(invalidSchemes: ["Other"], teamlessSchemes: ["App"]))
        #expect(discovery.candidates.isEmpty)
        do {
            _ = try discovery.select(answer: nil)
            Issue.record("A discovery without candidates selected one")
        } catch let error as OpsError {
            #expect(error.code == .configurationError)
            #expect(error.message.hasPrefix("No verified shared application scheme was found: App.xcodeproj: App [Release]: xcodebuild did not report DEVELOPMENT_TEAM"))
            #expect(error.message.contains("Signing & Capabilities") && error.message.contains("1 other candidate was also rejected"))
        }
    }

    @Test("a checkout without an Xcode container says so")
    func noContainerHeadline() async throws {
        let directory = try InitDiscoveryDirectory(); defer { directory.cleanup() }
        let discovery = try await directory.scan()
        #expect(throws: OpsError(code: .configurationError,
            message: "No Xcode project or workspace was found in the checkout. Pass the app's Git checkout as --checkout, then retry project configuration.",
            details: ["projectDiscovery": discovery.json])) { try discovery.select(answer: nil) }
    }

    @Test("dependency download failures and pinned probe timeouts stop discovery after one scheme",
          arguments: [CommandResult.TerminationReason.exited, .timedOut])
    func dependencyBlocker(_ termination: CommandResult.TerminationReason) async throws {
        let directory = try InitDiscoveryDirectory()
        defer { directory.cleanup() }
        try directory.scheme("App.xcodeproj", "App")
        try directory.scheme("App.xcodeproj", "Watch")
        try directory.scheme("App.xcodeproj", "WatchCatalog")
        try directory.write("App.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved", "{}")
        let runner = InitDiscoveryRunner(firstFailure: .init(
            standardError: termination == .exited ? "downloadError(synthetic-private-marker)" : "",
            exitCode: termination == .exited ? 74 : nil, durationMilliseconds: 1, terminationReason: termination))

        let failure = try #require(await #expect(throws: OpsError.self) { try await directory.scan(runner) })
        #expect(failure.message.contains("SwiftPM"))
        #expect(!failure.message.contains("synthetic-private-marker"))
        let probe = try #require(await runner.specs.first)
        #expect(await runner.specs.count == 1)
        guard case .object(let recovery)? = failure.details?["xcodePackageRecovery"] else {
            Issue.record("Missing Xcode package recovery"); return
        }
        #expect(recovery["workingDirectory"] == .string(directory.root.path))
        #expect(recovery["command"] == .array(([probe.executable.value] + probe.arguments.dropLast(2)
            + ["-resolvePackageDependencies", "-onlyUsePackageVersionsFromResolvedFile", "-disableAutomaticPackageResolution"]).map(JSONValue.string)))
        #expect(recovery["environment"] == .object(probe.environment.filter { ["HOME", "CFFIXED_USER_HOME", "DEVELOPER_DIR"].contains($0.key) }.mapValues(JSONValue.string)))
    }

    @Test("workspace project references contribute shared schemes and use the workspace probe")
    func workspaceReferences() async throws {
        let directory = try InitDiscoveryDirectory(); defer { directory.cleanup() }
        try directory.scheme("Sources/Mobile.xcodeproj", "Public Release", configuration: "Store")
        try directory.write("Delivery.xcworkspace/contents.xcworkspacedata", """
            <Workspace><Group location="group:Sources"><FileRef location="group:Mobile.xcodeproj"/></Group></Workspace>
            """)
        let runner = InitDiscoveryRunner()
        let discovery = try await directory.scan(runner)
        #expect(try discovery.select(answer: nil) == nil)
        let selected = try #require(discovery.candidates.first { $0.kind == .workspace })
        #expect(selected.kind == .workspace && selected.path == "Delivery.xcworkspace")
        #expect(selected.scheme == "Public Release" && selected.configuration == "Store")
        #expect(await runner.specs.first?.arguments.contains("-workspace") == true)
        #expect(discovery.candidates.contains { $0.path == "Sources/Mobile.xcodeproj" })
    }

    @Test("a directly nested project is a verified selectable candidate")
    func nestedProject() async throws {
        let directory = try InitDiscoveryDirectory(); defer { directory.cleanup() }
        try directory.scheme("Apps/iOS/Application.xcodeproj", "Shipping", configuration: "Store")
        let discovery = try await directory.scan()
        let selected = try #require(try discovery.select(answer: nil))
        #expect(selected.path == "Apps/iOS/Application.xcodeproj" && selected.configuration == "Store")
        #expect(try discovery.select(answer: selected.answer) == selected)
    }

    @Test("workspace references cannot import shared schemes from outside the checkout")
    func rejectsOutsideWorkspaceReferences() async throws {
        let directory = try InitDiscoveryDirectory(); defer { directory.cleanup() }
        let outside = try InitDiscoveryDirectory(); defer { outside.cleanup() }
        try outside.scheme("Outside.xcodeproj", "Outside")
        try directory.write("App.xcworkspace/contents.xcworkspacedata", """
            <Workspace><FileRef location="absolute:\(outside.root.path)/Outside.xcodeproj"/></Workspace>
            """)
        let runner = InitDiscoveryRunner()
        let discovery = try await directory.scan(runner)
        #expect(discovery.candidates.isEmpty && discovery.rejected.count == 1)
        #expect(await runner.specs.isEmpty)
        let error = #expect(throws: OpsError.self) { try discovery.select(answer: nil) }
        #expect(error?.message.contains("App.xcworkspace: no shared archive-enabled scheme; mark the app's scheme Shared") == true)
        #expect(error?.message.contains("registry entry") == false)
    }

    @Test("linked scheme files outside the checkout are not read as candidates")
    func rejectsOutsideSchemeFile() async throws {
        let directory = try InitDiscoveryDirectory(); defer { directory.cleanup() }
        let outside = try InitDiscoveryDirectory(); defer { outside.cleanup() }
        try outside.scheme("Outside.xcodeproj", "Outside")
        let schemes = directory.root.appendingPathComponent("App.xcodeproj/xcshareddata/xcschemes")
        try FileManager.default.createDirectory(at: schemes, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: schemes.appendingPathComponent("Outside.xcscheme"),
            withDestinationURL: outside.root.appendingPathComponent("Outside.xcodeproj/xcshareddata/xcschemes/Outside.xcscheme"))
        let runner = InitDiscoveryRunner()
        #expect(try await directory.scan(runner).candidates.isEmpty)
        #expect(await runner.specs.isEmpty)
    }

    @Test("project-internal workspaces, dependency containers and linked containers are not candidates")
    func excludesInternalAndDependencyContainers() async throws {
        let directory = try InitDiscoveryDirectory(); defer { directory.cleanup() }
        try directory.scheme("App.xcodeproj", "Shipping")
        try directory.scheme("App.xcodeproj/project.xcworkspace", "Internal")
        try directory.scheme("Pods/Dependency.xcodeproj", "Dependency")
        try FileManager.default.createSymbolicLink(at: directory.root.appendingPathComponent("Alias.xcodeproj"),
                                                   withDestinationURL: directory.root.appendingPathComponent("App.xcodeproj"))
        let discovery = try await directory.scan()
        #expect(discovery.candidates.map(\.scheme) == ["Shipping"])
    }

    @Test("duplicate shared scheme names in a workspace require repair", arguments: ["One", "Two"])
    func conflictingWorkspaceSchemes(secondConfiguration: String) async throws {
        let directory = try InitDiscoveryDirectory(); defer { directory.cleanup() }
        try directory.scheme("Sources/One.xcodeproj", "Shipping", configuration: "One")
        try directory.scheme("Sources/Two.xcodeproj", "Shipping", configuration: secondConfiguration)
        try directory.write("App.xcworkspace/contents.xcworkspacedata", """
            <Workspace><FileRef location="group:Sources/One.xcodeproj"/><FileRef location="group:Sources/Two.xcodeproj"/></Workspace>
            """)
        let runner = InitDiscoveryRunner()
        let discovery = try await directory.scan(runner)
        #expect(discovery.candidates.allSatisfy { $0.kind == .project })
        #expect(discovery.candidates.count == 2 && discovery.rejected.contains { $0.contains("multiple shared definitions") })
        #expect(await runner.specs.allSatisfy { !$0.arguments.contains("-workspace") })
    }

}
