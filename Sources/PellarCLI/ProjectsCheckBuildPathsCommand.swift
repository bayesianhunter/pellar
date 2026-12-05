import ArgumentParser
import Foundation
import PellarCore
import PellarExecution

public struct ProjectsCheckBuildPathsCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "check-build-paths",
        abstract: "Check Xcode working paths against the current user's active builds without starting Xcode or contacting Apple.")
    @OptionGroup public var global: GlobalOptions
    @Argument(help: "Registered project ID.") public var id: String
    @Option(name: .customLong("checkout"), help: "Existing absolute project checkout; may contain uncommitted work.")
    public var checkout: String
    @Option(name: .customLong("registry-directory"), help: "Absolute organization project-registry directory.")
    public var registryDirectory: String?
    public init() {}

    public func run() async throws {
        let project = try ReleaseProjectRegistry.load(id: id, from: ReleaseProjectRegistry.directories(registryDirectory))
        let directory = try ReleaseProjectRegistry.checkoutPath(checkout, project: project)
        _ = try await ReleaseProjectRegistry.verifyCheckout(project: project, checkout: directory,
            runner: SwiftSubprocessCommandRunner(), requireClean: false)
        let container = try project.container(in: directory)
        // Path-only checks must not read a project's secret-bearing xcconfig.
        let paths = project.xcode.buildOverrides.map {
            XcodeBuildOverrides(derivedDataPath: $0.derivedDataPath,
                clonedSourcePackagesDirPath: $0.clonedSourcePackagesDirPath, packageCachePath: $0.packageCachePath)
        } ?? XcodeBuildOverrides()
        let arguments = container.arguments + (try paths.arguments(in: directory))
        let report = XcodeBuildPathCheck.inspect(arguments: arguments, workingDirectory: directory)
        try report.requireNoConflict()
        ASCCommandSupport.emit(subcommand: "projects check-build-paths",
            data: report.json.merging(["projectID": .string(id), "checkout": .string(directory)]) { _, value in value },
            human: ["Xcode build-path check: \(report.status)"] + report.coverageGaps)
    }
}
