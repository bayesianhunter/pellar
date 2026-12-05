import PellarCore
@testable import PellarExecution
import Foundation
import Testing

@Suite("project and workspace routing")
struct AppReleaseContainerTests {
    @Test("selects the only top-level xcodeproj and passes -project to archive")
    func projectOnly() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("pellar-project-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let project = root.appendingPathComponent("SampleJournal.xcodeproj", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: false)

        let container = try XcodeBuildAdapterConfiguration.resolveContainer(
            projectDirectory: root.path)
        #expect(container.kind == .project)
        #expect(container.arguments.first == "-project")
        #expect(URL(fileURLWithPath: container.path).resolvingSymlinksInPath().path
                == project.resolvingSymlinksInPath().path)

        let config = try XcodeBuildAdapterConfiguration(
            projectDirectory: root.path, projectPath: project.path,
            executionPath: .cleanBuild, environment: [:])
        let adapter = XcodeBuildExecutionAdapter(
            runner: ScriptedCommandRunner([]), configuration: config)
        let args = try adapter.archiveCommand(plan: BuildPipelineTestSupport.plan()).arguments
        #expect(args.first == "-project")
        #expect(args.dropFirst().first == project.path)
        #expect(!args.contains("-workspace"))
    }

    @Test("workspace selection and conflicting explicit entries fail closed")
    func workspaceAndConflict() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("pellar-workspace-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = root.appendingPathComponent("App.xcworkspace", isDirectory: true)
        let project = root.appendingPathComponent("App.xcodeproj", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: false)
        let selected = try XcodeBuildAdapterConfiguration.resolveContainer(projectDirectory: root.path)
        #expect(selected.kind == .workspace)
        #expect(URL(fileURLWithPath: selected.path).resolvingSymlinksInPath().path
                == workspace.resolvingSymlinksInPath().path)
        #expect(throws: CommandBoundaryError.self) {
            _ = try XcodeBuildAdapterConfiguration.resolveContainer(
                projectDirectory: root.path, explicitWorkspacePath: workspace.path,
                explicitProjectPath: project.path)
        }
    }

    @Test("several project candidates do not get guessed")
    func ambiguousProjects() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("pellar-ambiguous-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for name in ["One.xcodeproj", "Two.xcodeproj"] {
            try FileManager.default.createDirectory(
                at: root.appendingPathComponent(name, isDirectory: true),
                withIntermediateDirectories: false)
        }
        #expect(throws: CommandBoundaryError.self) {
            _ = try XcodeBuildAdapterConfiguration.resolveContainer(projectDirectory: root.path)
        }
    }
}
