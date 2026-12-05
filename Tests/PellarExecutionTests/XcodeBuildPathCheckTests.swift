import Foundation
import Darwin
import PellarCore
@testable import PellarExecution
import Testing

@Suite("Xcode build path isolation")
struct XcodeBuildPathCheckTests {
    private func arguments(_ derived: String = "build/Archive", packages: String? = nil, cache: String = "build/Cache") -> [String] {
        ["-project", "/fixture/App.xcodeproj", "-derivedDataPath", derived, "-packageCachePath", cache]
            + (packages.map { ["-clonedSourcePackagesDirPath", $0] } ?? [])
    }

    @Test("independent working paths can share one native cache")
    func independentBuilds() throws {
        let peer = XcodeBuildProcess(pid: 123, arguments: arguments("build/Validation"), workingDirectory: "/fixture")
        let report = XcodeBuildPathCheck.inspect(arguments: arguments(), workingDirectory: "/fixture",
            snapshot: .init(processes: [peer]))
        #expect(report.status == "pass")
        #expect(report.packageCachePath == "/fixture/build/Cache")
        try report.requireNoConflict()
    }

    @Test("same and nested build roots block before Xcode starts", arguments: ["build/Archive", "build/Archive/Child", "build"])
    func overlappingBuilds(_ path: String) {
        let peer = XcodeBuildProcess(pid: 234, arguments: arguments(path), workingDirectory: "/fixture")
        let report = XcodeBuildPathCheck.inspect(arguments: arguments(), workingDirectory: "/fixture",
            snapshot: .init(processes: [peer]))
        #expect(report.status == "blocked")
        #expect(report.conflicts.contains { $0.pid == 234 })
        #expect(throws: OpsError.self) { try report.requireNoConflict() }
    }

    @Test("source packages collide even when compilation directories are separate")
    func sharedMutablePackages() {
        let peer = XcodeBuildProcess(pid: 345,
            arguments: arguments("build/Validation", packages: "build/Packages"), workingDirectory: "/fixture")
        let report = XcodeBuildPathCheck.inspect(arguments: arguments(packages: "build/Packages"),
            workingDirectory: "/fixture", snapshot: .init(processes: [peer]))
        #expect(report.conflicts.contains { $0.path == "/fixture/build/Packages" && $0.pid == 345 })
    }

    @Test("cache and mutable paths cannot contain each other", arguments: ["build/Archive", "build/Archive/Cache", "build"])
    func invalidCacheLayout(_ cache: String) {
        let report = XcodeBuildPathCheck.inspect(arguments: arguments(cache: cache), workingDirectory: "/fixture",
            snapshot: .init(processes: []))
        #expect(report.status == "blocked")
        #expect(report.conflicts.allSatisfy { $0.pid == nil })
    }

    @Test("a peer's cache cannot be this build's working directory")
    func crossRoleCollision() {
        let peer = XcodeBuildProcess(pid: 456,
            arguments: arguments("build/Validation", cache: "build/Archive"), workingDirectory: "/fixture")
        let report = XcodeBuildPathCheck.inspect(arguments: arguments(), workingDirectory: "/fixture",
            snapshot: .init(processes: [peer]))
        #expect(report.status == "blocked")
    }

    @Test("a build cannot write into another build's native cache")
    func inverseCrossRoleCollision() {
        let peer = XcodeBuildProcess(pid: 457,
            arguments: arguments("build/Cache", cache: "build/OtherCache"), workingDirectory: "/fixture")
        let report = XcodeBuildPathCheck.inspect(arguments: arguments(), workingDirectory: "/fixture",
            snapshot: .init(processes: [peer]))
        #expect(report.status == "blocked")
    }

    @Test("compilation cannot use the package working directory as its root")
    func invertedWorkingLayout() {
        for packages in ["build/Archive", "build"] {
            let report = XcodeBuildPathCheck.inspect(arguments: arguments(packages: packages, cache: "cache"),
                workingDirectory: "/fixture", snapshot: .init(processes: []))
            #expect(report.status == "blocked")
        }
    }

    @Test("ambiguous path flags are reported as incomplete evidence")
    func ambiguousFlags() {
        let report = XcodeBuildPathCheck.inspect(arguments: arguments() + ["-derivedDataPath", "another"],
            workingDirectory: "/fixture", snapshot: .init(processes: []))
        #expect(report.status == "unknown")
    }

    @Test("shared defaults on the same project are blocked with unresolved physical paths")
    func defaultPaths() {
        let args = ["-project", "/fixture/App.xcodeproj"]
        let report = XcodeBuildPathCheck.inspect(arguments: args, workingDirectory: "/fixture",
            snapshot: .init(processes: [.init(pid: 567, arguments: args, workingDirectory: "/fixture")]))
        #expect(report.status == "blocked")
        #expect(!report.coverageGaps.isEmpty)
    }

    @Test("unreadable processes and missing cwd never produce a pass")
    func incompleteEvidence() {
        let peer = XcodeBuildProcess(pid: 678, arguments: arguments(), workingDirectory: nil)
        for snapshot in [XcodeBuildProcessSnapshot(processes: [], enumerationSucceeded: false),
                         .init(processes: [], unreadablePIDs: [789]),
                         .init(processes: [], unclassifiedPIDs: [890]), .init(processes: [peer])] {
            let report = XcodeBuildPathCheck.inspect(arguments: arguments(), workingDirectory: "/fixture", snapshot: snapshot)
            #expect(report.status == "unknown")
            #expect(!report.coverageGaps.isEmpty)
        }
    }

    @Test("metadata denial, unexpected failures and short reads remain coverage gaps")
    func metadataFailureClassification() {
        for error in [EPERM, EACCES, EIO, 0] {
            #expect(XcodeBuildProcessSnapshot.metadataFailureNeedsCoverageGap(bytesRead: 0, errorCode: error))
        }
        #expect(XcodeBuildProcessSnapshot.metadataFailureNeedsCoverageGap(bytesRead: 1, errorCode: 0))
        #expect(XcodeBuildProcessSnapshot.metadataFailureNeedsCoverageGap(bytesRead: 1, errorCode: ESRCH))
        for error in [ESRCH, ENOENT] {
            #expect(!XcodeBuildProcessSnapshot.metadataFailureNeedsCoverageGap(bytesRead: 0, errorCode: error))
        }
    }

    @Test("fallback metadata excludes only confirmed other users or exited processes")
    func fallbackScopeClassification() {
        #expect(XcodeBuildProcessSnapshot.canExcludeProcess(owner: 0, state: Int8(SRUN), currentUser: 501))
        #expect(XcodeBuildProcessSnapshot.canExcludeProcess(owner: 501, state: Int8(SZOMB), currentUser: 501))
        for state in [SRUN, SSLEEP, SSTOP] {
            #expect(!XcodeBuildProcessSnapshot.canExcludeProcess(owner: 501, state: Int8(state), currentUser: 501))
        }
    }

    @Test("sibling names, spaces and exports do not create false conflicts")
    func noFalseConflicts() {
        let peers = [
            XcodeBuildProcess(pid: 111, arguments: arguments("build/Archive-old"), workingDirectory: "/fixture"),
            .init(pid: 222, arguments: arguments() + ["-exportArchive"], workingDirectory: "/fixture"),
            .init(pid: 333, arguments: arguments(), workingDirectory: "/another fixture")]
        let report = XcodeBuildPathCheck.inspect(arguments: arguments(), workingDirectory: "/fixture",
            snapshot: .init(processes: peers))
        #expect(report.status == "pass")
    }

    @Test("native argv parsing preserves spaces and empty arguments and discards environment")
    func nativeArguments() {
        var count = Int32(4)
        var bytes = withUnsafeBytes(of: &count) { Array($0) }
        bytes += Array("/usr/bin/xcodebuild\0\0xcodebuild\0-derivedDataPath\0/fixture/with spaces\0\0SECRET_TOKEN=never-emit\0".utf8)
        #expect(XcodeBuildProcessSnapshot.decodeArguments(bytes) == ["xcodebuild", "-derivedDataPath", "/fixture/with spaces", ""])
        #expect(XcodeBuildProcessSnapshot.decodeArguments([1, 2, 3]) == nil)
    }

    @Test("conflict reports do not expose unrelated process settings")
    func privateSettingsStayOutOfReports() throws {
        let peer = XcodeBuildProcess(pid: 777, arguments: arguments() + ["AUTH_TOKEN=private-fixture-value"], workingDirectory: "/fixture")
        let report = XcodeBuildPathCheck.inspect(arguments: arguments(), workingDirectory: "/fixture", snapshot: .init(processes: [peer]))
        let json = String(decoding: try JSONEncoder().encode(JSONValue.object(report.json)), as: UTF8.self)
        #expect(report.status == "blocked")
        #expect(!json.contains("AUTH_TOKEN"))
        #expect(!json.contains("private-fixture-value"))
    }

    @Test("symlink aliases of existing working roots are conflicts")
    func symlinkAlias() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("actual"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("alias"), withDestinationURL: root.appendingPathComponent("actual"))
        let peer = XcodeBuildProcess(pid: 444, arguments: arguments("alias"), workingDirectory: root.path)
        let report = XcodeBuildPathCheck.inspect(arguments: arguments("actual"), workingDirectory: root.path,
            snapshot: .init(processes: [peer]))
        #expect(report.status == "blocked")
    }

    @Test("creating a working directory does not change its canonical identity")
    func missingDirectoriesKeepIdentity() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("actual"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("alias"), withDestinationURL: root.appendingPathComponent("actual"))
        let args = arguments("alias/not-created/DerivedData")
        let before = XcodeBuildPathCheck.inspect(arguments: args, workingDirectory: root.path, snapshot: .init(processes: []))
        try FileManager.default.createDirectory(at: root.appendingPathComponent("actual/not-created/DerivedData/SourcePackages"), withIntermediateDirectories: true)
        let after = XcodeBuildPathCheck.inspect(arguments: args, workingDirectory: root.path, snapshot: .init(processes: []))
        #expect(before.workingPaths == after.workingPaths)
        let peer = XcodeBuildProcess(pid: 555, arguments: arguments("actual/not-created/DerivedData"), workingDirectory: root.path)
        #expect(XcodeBuildPathCheck.inspect(arguments: args, workingDirectory: root.path,
            snapshot: .init(processes: [peer])).status == "blocked")
    }
    @Test("case aliases of missing directories remain conflicts before and after creation")
    func missingCaseAliases() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let volume = try root.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey])
        let caseSensitive = try #require(volume.volumeSupportsCaseSensitiveNames as Bool?)
        let own = arguments("build/cold/DerivedData", cache: "cache")
        let peer = XcodeBuildProcess(pid: 556, arguments: arguments("build/Cold/DerivedData", cache: "cache"), workingDirectory: root.path)
        let before = XcodeBuildPathCheck.inspect(arguments: own, workingDirectory: root.path, snapshot: .init(processes: [peer]))
        #expect(before.status == (caseSensitive ? "pass" : "blocked"))
        try FileManager.default.createDirectory(at: root.appendingPathComponent("build/Cold/DerivedData"), withIntermediateDirectories: true)
        let after = XcodeBuildPathCheck.inspect(arguments: own, workingDirectory: root.path, snapshot: .init(processes: [peer]))
        #expect(after.status == before.status)
    }

    @Test("case aliases cannot hide local cache or package-working-directory overlaps")
    func localCaseAliases() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let volume = try root.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey])
        let caseSensitive = try #require(volume.volumeSupportsCaseSensitiveNames as Bool?)
        for args in [arguments("build/Cold", cache: "build/cold/Cache"),
                     arguments("build/Cold/DerivedData", packages: "build/cold", cache: "cache")] {
            let result = XcodeBuildPathCheck.inspect(arguments: args, workingDirectory: root.path, snapshot: .init(processes: []))
            #expect(result.status == (caseSensitive ? "pass" : "blocked"))
        }
    }

}
