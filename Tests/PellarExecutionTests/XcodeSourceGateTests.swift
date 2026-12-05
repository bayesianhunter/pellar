import PellarCore
@testable import PellarExecution
import Foundation
import Testing

@Suite("archive source gate")
struct XcodeSourceGateTests {
    @Test("a dirty tree or another commit closes the archive attempt before Xcode starts, observed by inert git", arguments: [
        ("0123456789abcdef0123456789abcdef01234567", "?? Untracked.swift\n"),
        ("fedcba9876543210fedcba9876543210fedcba98", ""),
    ])
    func repairableSourceFaults(head: String, status: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pellar-source-gate-\(UUID())").standardizedFileURL
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let plan = try BuildPipelineTestSupport.plan(root: root)
        let runner = ScriptedCommandRunner([
            .init(standardOutput: head.replacingOccurrences(of: "0123456789abcdef0123456789abcdef01234567", with: plan.source.commit),
                  exitCode: 0, durationMilliseconds: 0, terminationReason: .exited),
            .init(standardOutput: status, exitCode: 0, durationMilliseconds: 0, terminationReason: .exited),
        ])
        let configuration = try XcodeBuildAdapterConfiguration(projectDirectory: root.path,
            projectPath: root.appendingPathComponent("App.xcodeproj").path, executionPath: .cleanBuild, environment: [:])
        let adapter = XcodeBuildExecutionAdapter(runner: runner, configuration: configuration,
                                                 buildProcesses: { .init(processes: []) })
        let step = try #require(plan.steps.first { $0.kind == .archive })
        let result = try await adapter.apply(plan: plan, step: step, attemptID: UUID().uuidString.lowercased(), artifactFingerprint: nil)
        #expect(result.state == .abortedBeforeWrite)
        #expect(result.recoverySuggestion?.isEmpty == false)
        let commands = await runner.commands()
        #expect(commands.count == (status.isEmpty ? 2 : 3))
        #expect(commands.allSatisfy { $0.executable.value == "/usr/bin/git" })
        #expect(commands.allSatisfy { $0.arguments.starts(with: ["-c", "core.fsmonitor=false", "--no-optional-locks"]) })
    }
}
