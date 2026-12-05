import Foundation
import PellarCore
import PellarExecution

enum RepositoryObservation {
    static func read(runner: any CommandRunning, directory: String, remote: String = "origin", forPush: Bool = false) async throws -> RepositoryIdentity {
        guard !remote.isEmpty, !remote.hasPrefix("-"), !remote.contains(where: { $0.isWhitespace || $0 == "\0" }) else {
            throw OpsError(code: .configurationError, message: "A valid Git remote name is required.")
        }
        let result = await runner.run(try CommandSpec(executable: .absolutePath("/usr/bin/git"),
            arguments: CommandSpec.readOnlyGitArguments(["remote", "get-url", "--all"] + (forPush ? ["--push"] : []) + [remote]),
            environment: XcodeBuildAdapterConfiguration.defaultEnvironment(), workingDirectory: directory,
            outputLimitBytes: 64 * 1_024, lineLimitBytes: 8 * 1_024, timeoutSeconds: 60))
        guard result.succeeded else {
            // `git remote get-url` exits 2 only for an absent remote; stderr may be localized.
            throw OpsError(code: .configurationError, message: result.exitCode == 2
                ? "The checkout has no Git remote named \(remote). Add the app repository's HTTPS or SSH URL with `git remote add \(remote) <url>`, then retry."
                : "Cannot read Git remote \(remote) in the checkout. Check that it is a Git repository and that `git remote get-url \(remote)` prints the app repository's HTTPS or SSH URL (set it with `git remote add \(remote) <url>`), then retry.",
                details: ["gitRemote": .string(remote)])
        }
        return try RepositoryIdentity.fromGitRemotes(result.standardOutput.split(whereSeparator: \.isNewline).map(String.init))
    }
}
