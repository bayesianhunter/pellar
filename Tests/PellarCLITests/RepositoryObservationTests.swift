import Foundation
import PellarASC
@testable import PellarCLI
import PellarCore
import PellarExecution
import Testing

private actor RepositoryRunner: CommandRunning {
    let checkout: String
    let origins: String
    var specs: [CommandSpec] = []
    init(checkout: String, origins: String) { self.checkout = checkout; self.origins = origins }

    func run(_ spec: CommandSpec) async -> CommandResult {
        specs.append(spec)
        let output: String
        if spec.arguments.contains("--show-toplevel") { output = checkout }
        else if spec.arguments.contains("get-url") {
            #expect(spec.arguments.contains("--all"))
            output = origins
        } else if spec.arguments.contains("-showBuildSettings") {
            output = #"[{"buildSettings":{"WRAPPER_EXTENSION":"app","PRODUCT_NAME":"App","DEVELOPMENT_TEAM":"ABCDEFGHIJ","MARKETING_VERSION":"1.0","CURRENT_PROJECT_VERSION":"1","PRODUCT_BUNDLE_IDENTIFIER":"com.example.app"}}]"#
        } else {
            Issue.record("Unexpected command during repository identity preview")
            return .init(exitCode: 1, durationMilliseconds: 0, terminationReason: .exited)
        }
        return .init(standardOutput: output, exitCode: 0, durationMilliseconds: 0, terminationReason: .exited)
    }
}

private struct RepositoryAppTransport: ASCTransporting {
    func send(_ request: ASCRequest) async throws -> ASCResponse {
        #expect(request.method == "GET" && request.path == "/v1/apps")
        return .init(statusCode: 200, body: Data(#"{"data":[{"type":"apps","id":"1234567890","attributes":{"bundleId":"com.example.app"}}]}"#.utf8))
    }
}

@Suite("Observed Git repository configuration")
struct RepositoryObservationTests {
    @Test("GitLab identity is discovered without a host question or credentials")
    func gitlabPreview() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pellar-gitlab-preview-\(UUID())").standardizedFileURL
        defer { try? FileManager.default.removeItem(at: root) }
        let schemes = root.appendingPathComponent("Apps/App.xcodeproj/xcshareddata/xcschemes")
        try FileManager.default.createDirectory(at: schemes, withIntermediateDirectories: true)
        try Data(#"<Scheme><BuildAction><BuildActionEntries><BuildActionEntry buildForArchiving="YES"/></BuildActionEntries></BuildAction><ArchiveAction buildConfiguration="Store"/></Scheme>"#.utf8)
            .write(to: schemes.appendingPathComponent("Shipping.xcscheme"))
        let runner = RepositoryRunner(checkout: root.path,
            origins: "git@gitlab.example.com:group/mobile/app.git\nhttps://gitlab.example.com/group/mobile/app")
        let result = try await ASCOverrides.$environment.withValue(["HOME": root.path, "PELLAR_CONFIG": root.path + "/config.json"]) {
            try await ASCOverrides.$transport.withValue(RepositoryAppTransport()) {
                try await ProjectConfiguration.configure(.init(projectID: "app", registryDirectory: root.path + "/registry", checkout: root.path, online: true),
                    credentials: .init(), runner: runner)
            }
        }
        #expect(result.project?.repository == (try RepositoryIdentity(host: "gitlab.example.com", path: "group/mobile/app")))
        #expect(result.project?.releaseEnabled == false)
        #expect(result.configurationWritten == false)
        #expect(result.setup.status != .needsAnswer)
    }

    @Test("different origin identities block instead of choosing the first")
    func ambiguousOrigin() async {
        let runner = RepositoryRunner(checkout: "/synthetic", origins: "https://github.com/group/app\nhttps://gitlab.com/group/app")
        await #expect(throws: OpsError.self) { try await RepositoryObservation.read(runner: runner, directory: "/synthetic") }
        #expect(await runner.specs.count == 1)
    }

    @Test("a GitLab identity cannot cause a GitHub Release read")
    func nonGitHubSkipsGh() async throws {
        let runner = RepositoryRunner(checkout: "/synthetic", origins: "")
        let repository = try RepositoryIdentity(host: "gitlab.example.com", path: "group/app")
        let result = await ReleaseCompletionCheck(runner: runner, checkout: "/synthetic").releases(repository: repository, tagName: "v1.0")
        #expect(result == nil)
        #expect(await runner.specs.isEmpty)
    }
}

private struct FailingRemoteRunner: CommandRunning {
    let exitCode: Int32
    func run(_ spec: CommandSpec) async -> CommandResult {
        .init(standardError: "", exitCode: exitCode, durationMilliseconds: 0, terminationReason: .exited)
    }
}

@Suite("Unreadable Git remote recovery")
struct RepositoryRemoteRecoveryTests {
    @Test("an absent remote names git remote add; another failure names what to check", arguments: [
        (2, "The checkout has no Git remote named upstream. Add the app repository's HTTPS or SSH URL with `git remote add upstream <url>`, then retry."),
        (128, "Cannot read Git remote upstream in the checkout. Check that it is a Git repository and that `git remote get-url upstream` prints the app repository's HTTPS or SSH URL (set it with `git remote add upstream <url>`), then retry."),
    ])
    func remoteFailureRecovery(exitCode: Int32, message: String) async throws {
        await #expect(throws: OpsError(code: .configurationError, message: message, details: ["gitRemote": "upstream"])) {
            try await RepositoryObservation.read(runner: FailingRemoteRunner(exitCode: exitCode), directory: "/", remote: "upstream")
        }
    }
}
