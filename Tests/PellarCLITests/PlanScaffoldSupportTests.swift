import PellarCore
import PellarExecution
import Foundation
import Testing

@testable import PellarCLI

@Suite("plan scaffold decisions")
struct PlanScaffoldSupportTests {
    @Test("Xcode errors inside successful JSON block discovery without exposing private paths")
    func embeddedSettingsError() {
        let json = #"[{"buildSettings":{},"error":"NSCocoaErrorDomain Code=513 /private-account-name/cache"}]"#
        #expect {
            _ = try XcodeBuildIdentityProbe.identity(fromShowBuildSettingsJSON: json)
        } throws: {
            guard let error = $0 as? OpsError else { return false }
            return error.details?["xcodeDiscoveryBlocked"] == true && error.message.contains("write access")
                && !error.message.contains("private-account-name")
        }
    }

    @Test("the next build number comes from App Store Connect, never from the project")
    func nextBuildNumberFromRemote() throws {
        // The project's CURRENT_PROJECT_VERSION stays at its checked-in value
        // while App Store Connect moves on; deriving locally would collide.
        #expect(try PlanScaffoldSupport.nextBuildNumber(
            fromRemoteVersions: ["11", "10", "9"]
        ) == "12")
        #expect(try PlanScaffoldSupport.nextBuildNumber(
            fromRemoteVersions: ["7", nil, "11", "8"]
        ) == "12")
    }

    @Test("a non-integer remote build refuses instead of silently under-counting")
    func nextBuildNumberRefusesNonInteger() {
        // Skipping "13.1" would yield "13", which App Store Connect rejects at
        // upload — after a full archive and export.
        #expect {
            _ = try PlanScaffoldSupport.nextBuildNumber(fromRemoteVersions: ["12", "13.1"])
        } throws: { ($0 as? OpsError)?.code == .remoteStateError }
    }

    @Test("a marketing version with no builds yet starts at 1")
    func nextBuildNumberStartsNewTrain() throws {
        // The caller scopes versions to one train, so empty means a new
        // marketing version rather than an empty app.
        #expect(try PlanScaffoldSupport.nextBuildNumber(fromRemoteVersions: []) == "1")
        #expect(try PlanScaffoldSupport.nextBuildNumber(fromRemoteVersions: [nil]) == "1")
    }

    @Test("group resolution never disagrees with beta-groups list")
    func resolveGroupsMatchesEligibility() throws {
        // Every shape the classifier calls ineligible must be refused here too.
        // A silently downgraded ambiguous group passes plan validation and
        // fails only at distribute-testflight, after upload and review.
        for candidate in [
            PlanScaffoldSupport.GroupCandidate(
                id: "amb", isInternal: nil, hasAccessToAllBuilds: nil
            ),
            .init(id: "amb2", isInternal: nil, hasAccessToAllBuilds: true),
            .init(id: "extauto", isInternal: false, hasAccessToAllBuilds: true),
            .init(id: "intunknown", isInternal: true, hasAccessToAllBuilds: nil),
            .init(id: "intman", isInternal: true, hasAccessToAllBuilds: false),
        ] {
            let resolved = try PlanScaffoldSupport.resolveGroups(
                candidates: [candidate], requested: [], betaReviewSubmitted: true
            )
            #expect(resolved.isEmpty, "\(candidate.id) must not enter a plan")
            #expect(
                BetaGroupEligibility.classify(
                    isInternalGroup: candidate.isInternal,
                    hasAccessToAllBuilds: candidate.hasAccessToAllBuilds
                ).planEligibility != "eligible"
            )
        }
    }

    @Test("eligible groups are canonically ordered with their audience and distribution")
    func resolveGroupsOrdersEligible() throws {
        let resolved = try PlanScaffoldSupport.resolveGroups(
            candidates: [
                .init(id: "c86f", isInternal: false, hasAccessToAllBuilds: nil),
                .init(id: "49d4", isInternal: true, hasAccessToAllBuilds: true),
            ],
            requested: ["c86f", "49d4"],
            betaReviewSubmitted: true
        )
        #expect(resolved == [
            .init(id: "49d4", audience: "internal", distribution: "automatic"),
            .init(id: "c86f", audience: "external", distribution: "manual"),
        ])
    }

    @Test("Beta Review intent cannot silently select every eligible external group")
    func externalTargetsRequireExplicitSelection() {
        #expect {
            _ = try PlanScaffoldSupport.resolveGroups(
                candidates: [
                    .init(id: "internal", isInternal: true, hasAccessToAllBuilds: true),
                    .init(id: "external-one", isInternal: false, hasAccessToAllBuilds: nil),
                    .init(id: "external-two", isInternal: false, hasAccessToAllBuilds: nil),
                ], requested: [], betaReviewSubmitted: true
            )
        } throws: { error in
            guard let ops = error as? OpsError else { return false }
            return ops.code == .usageError && ops.message.contains("explicit --group")
        }
    }

    @Test("--group selects exactly the requested groups")
    func resolveGroupsHonoursSelection() throws {
        // Without this, scaffolding distributes a build to a tester group the
        // operator explicitly did not choose — and the draft stays valid.
        let resolved = try PlanScaffoldSupport.resolveGroups(
            candidates: [
                .init(id: "aaaa", isInternal: false, hasAccessToAllBuilds: nil),
                .init(id: "bbbb", isInternal: false, hasAccessToAllBuilds: nil),
            ],
            requested: ["bbbb"],
            betaReviewSubmitted: true
        )
        #expect(resolved.map(\.id) == ["bbbb"])
    }

    @Test("an external group without submit intent is refused, not silently included")
    func externalGroupRequiresSubmitIntent() throws {
        let candidates: [PlanScaffoldSupport.GroupCandidate] = [
            .init(id: "ext", isInternal: false, hasAccessToAllBuilds: nil),
            .init(id: "int", isInternal: true, hasAccessToAllBuilds: true),
        ]
        // validateDraft rejects external groups unless Beta App Review is
        // submitted, so the default selection must not include them.
        let defaulted = try PlanScaffoldSupport.resolveGroups(
            candidates: candidates, requested: [], betaReviewSubmitted: false
        )
        #expect(defaulted.map(\.id) == ["int"])

        // Asking for one explicitly must say why rather than drop it.
        #expect {
            _ = try PlanScaffoldSupport.resolveGroups(
                candidates: candidates, requested: ["ext"], betaReviewSubmitted: false
            )
        } throws: { error in
            guard let ops = error as? OpsError, ops.code == .usageError else { return false }
            return ops.message.contains("external_group_requires_beta_review_submit")
        }
    }

    @Test("an explicit manual internal target blocks the whole release selection", arguments: [false, true])
    func requestedManualGroup(review: Bool) {
        #expect {
            _ = try PlanScaffoldSupport.resolveGroups(candidates: [
                .init(id: "automatic", isInternal: true, hasAccessToAllBuilds: true),
                .init(id: "manual", isInternal: true, hasAccessToAllBuilds: false),
            ], requested: ["automatic", "manual"], betaReviewSubmitted: review)
        } throws: { error in
            guard let ops = error as? OpsError, ops.code == .usageError else { return false }
            return ops.message.contains("manual (unsupported_internal_manual_assignment)")
        }
    }

    @Test("an explicitly requested ineligible group names its blocker")
    func requestedIneligibleGroupFails() {
        #expect {
            _ = try PlanScaffoldSupport.resolveGroups(
                candidates: [.init(id: "ffff", isInternal: true, hasAccessToAllBuilds: nil)],
                requested: ["ffff"],
                betaReviewSubmitted: true
            )
        } throws: { error in
            guard let ops = error as? OpsError, ops.code == .usageError else { return false }
            return ops.message.contains("ambiguous_official_group_attributes")
        }
    }

    @Test("what-to-test locales are parsed, deduplicated, and canonically sorted")
    func parseWhatToTest() throws {
        let entries = try PlanScaffoldSupport.parseWhatToTest([
            "zh-Hans=/tmp/zh.txt", "en-US=/tmp/en.txt",
        ])
        #expect(entries.map(\.locale) == ["en-US", "zh-Hans"])
        #expect(entries[1].path == "/tmp/zh.txt")
    }

    @Test("malformed, relative, untrimmed, or duplicated what-to-test input fails closed")
    func parseWhatToTestRejects() {
        for bad in [
            ["zh-Hans"], ["zh-Hans=relative/path.txt"], ["=/tmp/a.txt"],
            [" zh-Hans=/tmp/a.txt"],
        ] {
            #expect { _ = try PlanScaffoldSupport.parseWhatToTest(bad) } throws: {
                ($0 as? OpsError)?.code == .usageError
            }
        }
        #expect {
            _ = try PlanScaffoldSupport.parseWhatToTest([
                "zh-Hans=/tmp/a.txt", "zh-Hans=/tmp/b.txt",
            ])
        } throws: { ($0 as? OpsError)?.code == .usageError }
    }

    @Test("export options keep the plan's build number and stay local")
    func exportOptions() throws {
        let options = PlanScaffoldSupport.exportOptions(teamID: "EXAMPLE123")
        #expect(
            Set(options.keys) == [
                "method", "teamID", "signingStyle", "uploadSymbols", "destination",
                "manageAppVersionAndBuildNumber",
            ]
        )
        // Xcode rewriting the build number would break the plan binding after
        // a full archive has already been paid for.
        #expect(options["manageAppVersionAndBuildNumber"] as? Bool == false)
        // The separately authorized upload step owns the transfer.
        #expect(options["destination"] as? String == "export")
        #expect(options["method"] as? String == "app-store-connect")
        #expect(options["uploadSymbols"] as? Bool == true)
        #expect(options["teamID"] as? String == "EXAMPLE123")
        _ = try PropertyListSerialization.data(
            fromPropertyList: options, format: .xml, options: 0
        )
    }
}

@Suite("plan scaffold output is a plan create input")
struct PlanScaffoldDraftTests {
    /// Exercises the real assembly, not a JSON mirror of it.
    @Test("a scaffolded submit draft survives ReleasePlanFactory.create")
    func scaffoldedDraftCreatesAPlan() async throws {
        let inputs = try await Self.inputs(betaReview: "submit")
        let draft = try inputs.draft(
            repository: try! RepositoryIdentity(host: "github.com", path: "example-owner/sample"),
            sourceCommit: String(repeating: "a", count: 40),
            build: "13",
            groups: try PlanScaffoldSupport.resolveGroups(
                candidates: Self.candidates, requested: Self.candidates.map(\.id), betaReviewSubmitted: true
            ),
            review: .init(
                notes: "使用提供的演示账号登录。",
                contactFirstName: "Sam", contactLastName: "Example",
                contactEmail: "release@example.com", contactPhone: "+86-10000000000",
                demoAccountRequired: true, demoAccountName: "13600000000"
            )
        )

        let plan = try ReleasePlanFactory.create(from: draft)
        try ReleasePlanFactory.validate(plan)
        #expect(plan.steps.contains { $0.kind == .syncBetaReviewMetadata })
        #expect(plan.steps.contains { $0.kind == .submitBetaReview })
        #expect(plan.release.build == "13")
        #expect(plan.artifact.path.hasSuffix("/export/PellarSample.ipa"))
    }

    @Test("a scaffolded internal-only draft survives ReleasePlanFactory.create")
    func scaffoldedInternalDraftCreatesAPlan() async throws {
        let inputs = try await Self.inputs(betaReview: "none", whatToTest: [])
        let draft = try inputs.draft(
            repository: try! RepositoryIdentity(host: "github.com", path: "example-owner/sample"),
            sourceCommit: String(repeating: "b", count: 40),
            build: "1",
            groups: try PlanScaffoldSupport.resolveGroups(
                candidates: Self.candidates, requested: [], betaReviewSubmitted: false
            ),
            review: nil
        )

        let plan = try ReleasePlanFactory.create(from: draft)
        try ReleasePlanFactory.validate(plan)
        // The external group must have been left out, or plan create would
        // have refused the draft.
        #expect(plan.testFlight.groups.map(\.id) == ["49d4fd37"])
        #expect(!plan.steps.contains { $0.kind == .submitBetaReview })
        #expect(plan.testFlight.reviewAccess == nil)
    }

    @Test("what-to-test copy reaches the draft byte for byte")
    func whatToTestSurvives() async throws {
        let inputs = try await Self.inputs(betaReview: "submit")
        let draft = try inputs.draft(
            repository: try! RepositoryIdentity(host: "github.com", path: "example-owner/sample"),
            sourceCommit: String(repeating: "c", count: 40),
            build: "13",
            groups: try PlanScaffoldSupport.resolveGroups(
                candidates: Self.candidates, requested: Self.candidates.map(\.id), betaReviewSubmitted: true
            ),
            review: .init(
                notes: "n", contactFirstName: "a", contactLastName: "b",
                contactEmail: "c@d.e", contactPhone: "+1",
                demoAccountRequired: false, demoAccountName: nil
            )
        )
        #expect(draft.testFlight.whatToTest.map(\.locale) == ["zh-Hans"])
        #expect(draft.testFlight.whatToTest[0].text == Self.copy)
    }

    private static let copy = "修复：首页最近训练的日历跳转。\n第二行。"

    private static let candidates: [PlanScaffoldSupport.GroupCandidate] = [
        .init(id: "49d4fd37", isInternal: true, hasAccessToAllBuilds: true),
        .init(id: "c86f6604", isInternal: false, hasAccessToAllBuilds: nil),
    ]

    private static func inputs(
        betaReview: String,
        whatToTest: [String]? = nil
    ) async throws -> PlanScaffoldInputs {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("scaffold-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let copyFile = directory.appendingPathComponent("wtt.txt")
        try Data(copy.utf8).write(to: copyFile)
        return try await PlanScaffoldInputs(
            app: "1234567890",
            scheme: "PellarSample",
            configuration: "Release",
            projectDirectory: "/absolute/repo",
            outputDirectory: "/absolute/private-release",
            productName: "PellarSample",
            teamID: "EXAMPLE123",
            marketingVersion: "1.8.0",
            bundleIdentifier: "com.example.SampleApp",
            betaReview: betaReview,
            whatToTest: whatToTest ?? ["zh-Hans=\(copyFile.path)"],
            group: [],
            probeXcodeIdentity: unusedXcodeProbe
        )
    }
}

/// Fails the test if it runs. Cases that state all four identifiers must never
/// reach Xcode — a probe there would be an unannounced package-graph resolve in
/// the middle of a release.
private func unusedXcodeProbe() async throws -> XcodeIdentity {
    Issue.record("plan scaffold probed Xcode although every identifier was stated")
    return XcodeIdentity(
        productName: "unused", teamID: "unused",
        marketingVersion: "unused", bundleIdentifier: "unused"
    )
}

@Test("a product name with a path separator is refused, stated or probed")
func productNameMustBeOneComponent() async {
    await #expect {
        _ = try await PlanScaffoldInputs(
            app: "a", scheme: "s", configuration: "Release",
            projectDirectory: "/repo", outputDirectory: "/out",
            productName: "Sample/Ops", teamID: "T", marketingVersion: "1.0",
            bundleIdentifier: "com.example", betaReview: "none",
            whatToTest: [], group: [], probeXcodeIdentity: unusedXcodeProbe
        )
    } throws: { ($0 as? OpsError)?.code == .usageError }

    // The guard runs after resolution, so a project reporting a PRODUCT_NAME
    // with a separator is refused on the same terms as a typed one.
    await #expect {
        _ = try await PlanScaffoldInputs(
            app: "a", scheme: "s", configuration: "Release",
            projectDirectory: "/repo", outputDirectory: "/out",
            productName: nil, teamID: nil, marketingVersion: nil,
            bundleIdentifier: nil, betaReview: "none",
            whatToTest: [], group: [],
            probeXcodeIdentity: {
                XcodeIdentity(
                    productName: "Sample/Ops", teamID: "T",
                    marketingVersion: "1.0", bundleIdentifier: "com.example"
                )
            }
        )
    } throws: { ($0 as? OpsError)?.code == .usageError }
}

@Test("--output-directory must be absolute and normalized")
func outputDirectoryMustBeNormalized() async {
    for bad in ["relative/out", "/out/../out"] {
        await #expect {
            _ = try await PlanScaffoldInputs(
                app: "a", scheme: "s", configuration: "Release",
                projectDirectory: "/repo", outputDirectory: bad,
                productName: "PellarSample", teamID: "T", marketingVersion: "1.0",
                bundleIdentifier: "com.example", betaReview: "none",
                whatToTest: [], group: [], probeXcodeIdentity: unusedXcodeProbe
            )
        } throws: { ($0 as? OpsError)?.code == .usageError }
    }
}

@Test("what-to-test is refused without submit intent and required with it")
func whatToTestIntentCoupling() async throws {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("scaffold-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let file = directory.appendingPathComponent("wtt.txt")
    try Data("copy".utf8).write(to: file)

    // Sealed into the plan hash but never written to App Store Connect.
    await #expect {
        _ = try await PlanScaffoldInputs(
            app: "a", scheme: "s", configuration: "Release",
            projectDirectory: "/repo", outputDirectory: "/out",
            productName: "PellarSample", teamID: "T", marketingVersion: "1.0",
            bundleIdentifier: "com.example", betaReview: "none",
            whatToTest: ["zh-Hans=\(file.path)"], group: [],
            probeXcodeIdentity: unusedXcodeProbe
        )
    } throws: { ($0 as? OpsError)?.code == .usageError }

    await #expect {
        _ = try await PlanScaffoldInputs(
            app: "a", scheme: "s", configuration: "Release",
            projectDirectory: "/repo", outputDirectory: "/out",
            productName: "PellarSample", teamID: "T", marketingVersion: "1.0",
            bundleIdentifier: "com.example", betaReview: "submit",
            whatToTest: [], group: [], probeXcodeIdentity: unusedXcodeProbe
        )
    } throws: { ($0 as? OpsError)?.code == .usageError }
}

@Suite("plan scaffold Xcode identity")
struct XcodeIdentityResolutionTests {
    private static let showBuildSettings = """
        [ { "action" : "build", "target" : "PellarSample", "buildSettings" : {
            "WRAPPER_EXTENSION" : "app",
            "PRODUCT_NAME" : "PellarSample",
            "DEVELOPMENT_TEAM" : "EXAMPLE123",
            "MARKETING_VERSION" : "1.8.0",
            "PRODUCT_BUNDLE_IDENTIFIER" : "com.example.SampleApp" } } ]
        """

    private static func inputs(
        productName: String? = nil,
        teamID: String? = nil,
        marketingVersion: String? = nil,
        bundleIdentifier: String? = nil,
        probe: @escaping () async throws -> XcodeIdentity
    ) async throws -> PlanScaffoldInputs {
        try await PlanScaffoldInputs(
            app: "a", scheme: "PellarSample", configuration: "Release",
            projectDirectory: "/repo", outputDirectory: "/out",
            productName: productName, teamID: teamID,
            marketingVersion: marketingVersion, bundleIdentifier: bundleIdentifier,
            betaReview: "none", whatToTest: [], group: [],
            probeXcodeIdentity: probe
        )
    }

    private static func probed() -> XcodeIdentity {
        try! XcodeBuildIdentityProbe.identity(fromShowBuildSettingsJSON: showBuildSettings)
    }

    @Test("omitting every identifier reads all four from the project")
    func probesWhenNothingStated() async throws {
        let inputs = try await Self.inputs(probe: { Self.probed() })
        #expect(inputs.productName == "PellarSample")
        #expect(inputs.teamID == "EXAMPLE123")
        #expect(inputs.marketingVersion == "1.8.0")
        #expect(inputs.bundleIdentifier == "com.example.SampleApp")
        #expect(inputs.identitySource == .probed)
    }

    /// The probe is a default, not an override: an operator releasing a
    /// version the project has not been bumped to must still win.
    @Test("a stated identifier wins over the probed one")
    func statedWinsOverProbed() async throws {
        let inputs = try await Self.inputs(
            marketingVersion: "1.9.0", probe: { Self.probed() }
        )
        #expect(inputs.marketingVersion == "1.9.0")
        #expect(inputs.productName == "PellarSample")
        #expect(inputs.identitySource == .mixed)
    }

    /// A usage error that cannot possibly need the project must not cost a
    /// package-graph resolve first.
    @Test("options are validated before Xcode is consulted")
    func cheapFailuresPrecedeTheProbe() async {
        await #expect {
            _ = try await PlanScaffoldInputs(
                app: "a", scheme: "PellarSample", configuration: "Release",
                projectDirectory: "/repo", outputDirectory: "/out",
                productName: nil, teamID: nil, marketingVersion: nil,
                bundleIdentifier: nil, betaReview: "sumbit",
                whatToTest: [], group: [],
                probeXcodeIdentity: {
                    Issue.record("Xcode was probed before --beta-review was validated")
                    return Self.probed()
                }
            )
        } throws: { ($0 as? OpsError)?.code == .usageError }
    }
}

/// Records the spec instead of running anything, so the probe's own command
/// line is an assertion rather than something only a real archive would reveal.
private actor RecordingCommandRunner: CommandRunning {
    private(set) var specs: [CommandSpec] = []
    private let standardOutput: String

    init(standardOutput: String) { self.standardOutput = standardOutput }

    func run(_ spec: CommandSpec) async -> CommandResult {
        specs.append(spec)
        return CommandResult(
            standardOutput: standardOutput,
            exitCode: 0,
            durationMilliseconds: 1,
            terminationReason: .exited
        )
    }
}

@Suite("the probe reads the workspace the release will archive")
struct XcodeProbeWorkspaceTests {
    /// `run reconcile/resume` accept their own `--workspace`. Probing the
    /// derived default while the archive uses another one binds identifiers
    /// from a workspace this release never builds, and only fails at archive.
    @Test("an explicit workspace is what gets probed")
    func probesTheGivenWorkspace() async throws {
        let runner = RecordingCommandRunner(standardOutput: """
            [ { "buildSettings" : { "WRAPPER_EXTENSION" : "app",
                "PRODUCT_NAME" : "PellarSample", "DEVELOPMENT_TEAM" : "T",
                "MARKETING_VERSION" : "1.8.0",
                "PRODUCT_BUNDLE_IDENTIFIER" : "com.example" } } ]
            """)
        _ = try await XcodeBuildIdentityProbe(
            runner: runner,
            projectDirectory: "/repo",
            container: XcodeContainer(kind: .workspace, path: "/elsewhere/Other.xcworkspace"),
            scheme: "PellarSample",
            configuration: "Release"
        ).identity()

        let arguments = try #require(await runner.specs.first?.arguments)
        let workspace = try #require(
            arguments.firstIndex(of: "-workspace").map { arguments[$0 + 1] }
        )
        #expect(workspace == "/elsewhere/Other.xcworkspace")
        #expect(!arguments.contains("/repo/Sample.xcworkspace"))
    }
}

@Suite("private release output paths")
struct PrivateReleaseOutputTests {
    @Test("a different Git worktree rejects future private release output")
    func rejectsOtherRepositoryAndMissingNestedOutput() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("pellar-other-repo-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let otherRepo = root.appendingPathComponent("another-app-repository", isDirectory: true)
        try FileManager.default.createDirectory(at: otherRepo, withIntermediateDirectories: true)
        let git = Process()
        git.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        git.arguments = ["init", "-q", otherRepo.path]
        try git.run()
        git.waitUntilExit()
        #expect(git.terminationStatus == 0)
        let unpublished = otherRepo.appendingPathComponent("new/private/run", isDirectory: true)
        // No generated folder exists. The policy must inspect an existing parent.
        #expect(!FileManager.default.fileExists(atPath: unpublished.path))
        #expect(throws: OpsError.self) {
            try PrivateReleaseOutputPolicy.requireOutsideGitCheckout(unpublished.path)
        }
        let outside = root.appendingPathComponent("private-release/run", isDirectory: true)
        try PrivateReleaseOutputPolicy.requireOutsideGitCheckout(outside.path)
    }

    @Test("a symlink into a git repository is forbidden for release artifacts")
    func rejectsSymlinkIntoRepository() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("pellar-output-git-\(UUID().uuidString)", isDirectory: true)
        let nested = root.appendingPathComponent("inside", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let git = Process()
        git.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        git.arguments = ["init", "-q", root.path]
        try git.run()
        git.waitUntilExit()
        #expect(git.terminationStatus == 0)

        let alias = FileManager.default.temporaryDirectory
            .appendingPathComponent("pellar-output-alias-\(UUID().uuidString)")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: nested)
        defer { try? FileManager.default.removeItem(at: alias) }

        let facts = GitFacts(runner: SwiftSubprocessCommandRunner(), directory: root.path)
        await #expect(throws: OpsError.self) {
            try await facts.rejectOutputInsideRepository(alias.path)
        }
    }
}

@Suite("Xcode .xcodeproj identity probe")
struct XcodeProjectProbeTests {
    @Test("identity probing refuses overlapping paths without running Xcode")
    func busyPathsPreventProbe() async throws {
        let runner = RecordingCommandRunner(standardOutput: "should not be read")
        let peer = XcodeBuildProcess(pid: 123, arguments: ["-derivedDataPath", "/repo/build/Archive"], workingDirectory: "/repo")
        let probe = XcodeBuildIdentityProbe(runner: runner, projectDirectory: "/repo",
            container: .init(kind: .project, path: "/repo/App.xcodeproj"), scheme: "App", configuration: "Release",
            buildOverrides: .init(derivedDataPath: "build/Archive"), buildProcesses: { .init(processes: [peer]) })
        await #expect(throws: OpsError.self) { try await probe.identity() }
        #expect(await runner.specs.isEmpty)
    }

    @Test("an unconfigured identity probe uses the same automatic paths as archive")
    func automaticProbePaths() async throws {
        let runner = RecordingCommandRunner(standardOutput: """
            [{"buildSettings":{"WRAPPER_EXTENSION":"app","PRODUCT_NAME":"App","DEVELOPMENT_TEAM":"TEAM123456",
            "MARKETING_VERSION":"1.0","PRODUCT_BUNDLE_IDENTIFIER":"com.example.app"}}]
            """)
        let inspected = try await XcodeBuildIdentityProbe(runner: runner, projectDirectory: "/repo",
            container: .init(kind: .project, path: "/repo/App.xcodeproj"), scheme: "App", configuration: "Release",
            buildProcesses: { .init(processes: []) }).inspect()
        #expect(inspected.buildPaths.status == "pass")
        #expect(inspected.buildPaths.workingPaths.count == 2)
        #expect(inspected.buildPaths.packageCachePath != nil)
        let arguments = try #require(await runner.specs.first?.arguments)
        for flag in ["-derivedDataPath", "-clonedSourcePackagesDirPath", "-packageCachePath"] {
            #expect(arguments.contains(flag))
        }
        let expected = try XcodeBuildOverrides().arguments(in: "/repo")
        #expect(Array(arguments.dropFirst(2).prefix(expected.count)) == expected)
    }

    @Test("the project probe uses -project and never -workspace")
    func usesSelectedProject() async throws {
        let runner = RecordingCommandRunner(standardOutput: """
            [ { "buildSettings": {
                "WRAPPER_EXTENSION": "app", "PRODUCT_NAME": "SampleJournal",
                "DEVELOPMENT_TEAM": "EXAMPLE123",
                "MARKETING_VERSION": "0.5.0",
                "PRODUCT_BUNDLE_IDENTIFIER": "com.example.SampleJournal"
              } } ]
            """)
        let container = XcodeContainer(kind: .project, path: "/repo/SampleJournal.xcodeproj")
        let identity = try await XcodeBuildIdentityProbe(
            runner: runner, projectDirectory: "/repo", container: container,
            scheme: "SampleJournal", configuration: "Release",
            buildOverrides: .init(derivedDataPath: "build/ArchiveDerivedData",
                clonedSourcePackagesDirPath: "build/ArchivePackages",
                packageCachePath: "build/Shared Cache")).identity()
        #expect(identity.bundleIdentifier == "com.example.SampleJournal")
        let args = try #require(await runner.specs.first?.arguments)
        #expect(args.first == "-project")
        #expect(args.dropFirst().first == "/repo/SampleJournal.xcodeproj")
        #expect(!args.contains("-workspace"))
        #expect(args.contains("-derivedDataPath"))
        #expect(args.contains("/repo/build/ArchiveDerivedData"))
        #expect(args.contains("-clonedSourcePackagesDirPath"))
        #expect(args.contains("/repo/build/ArchivePackages"))
        #expect(args.contains("-packageCachePath"))
        #expect(args.contains("/repo/build/Shared Cache"))
    }
}

@Suite("xcodebuild -showBuildSettings parsing")
struct XcodeBuildSettingsParsingTests {
    @Test("the application target's four identifiers are read")
    func readsApplicationTarget() throws {
        let identity = try XcodeBuildIdentityProbe.identity(
            fromShowBuildSettingsJSON: """
                [ { "buildSettings" : { "WRAPPER_EXTENSION" : "framework",
                      "PRODUCT_NAME" : "Shared" } },
                  { "buildSettings" : { "WRAPPER_EXTENSION" : "app",
                      "PRODUCT_NAME" : "PellarSample", "DEVELOPMENT_TEAM" : "T",
                      "MARKETING_VERSION" : "1.8.0",
                      "PRODUCT_BUNDLE_IDENTIFIER" : "com.example" } } ]
                """
        )
        #expect(identity.productName == "PellarSample")
        #expect(identity.bundleIdentifier == "com.example")
    }

    /// Guessing which application a release binds is exactly the class of
    /// silent mistake this command exists to remove, so ambiguity refuses.
    @Test("zero or several application targets refuse rather than pick one")
    func refusesAmbiguousTargets() {
        let app = """
            { "buildSettings" : { "WRAPPER_EXTENSION" : "app", "PRODUCT_NAME" : "A", \
            "DEVELOPMENT_TEAM" : "T", "MARKETING_VERSION" : "1.0", \
            "PRODUCT_BUNDLE_IDENTIFIER" : "com.example" } }
            """
        for json in ["[]", "[\(app),\(app)]"] {
            #expect(throws: OpsError.self) {
                try XcodeBuildIdentityProbe.identity(fromShowBuildSettingsJSON: json)
            }
        }
    }

    @Test("a missing or blank setting refuses instead of scaffolding an empty value")
    func refusesMissingSettings() {
        for missing in ["DEVELOPMENT_TEAM", "MARKETING_VERSION", "PRODUCT_BUNDLE_IDENTIFIER"] {
            var settings = [
                "WRAPPER_EXTENSION": "app", "PRODUCT_NAME": "PellarSample",
                "DEVELOPMENT_TEAM": "T", "MARKETING_VERSION": "1.0",
                "PRODUCT_BUNDLE_IDENTIFIER": "com.example",
            ]
            settings[missing] = "   "
            let json = String(
                data: try! JSONSerialization.data(withJSONObject: [["buildSettings": settings]]),
                encoding: .utf8
            )!
            #expect(throws: OpsError.self) {
                try XcodeBuildIdentityProbe.identity(fromShowBuildSettingsJSON: json)
            }
        }
    }

    /// The probe also serves projects configure, preflight and versions, which take no identity flags.
    @Test("probe failures point to the Xcode settings and name plan scaffold as the only flag override")
    func failureNamesTheEscapeHatch() {
        let error = #expect(throws: OpsError.self) {
            try XcodeBuildIdentityProbe.identity(fromShowBuildSettingsJSON: "not json")
        }
        #expect(error?.message.contains("fix them in Xcode or its xcconfig") == true)
        #expect(error?.message.contains("Only `plan scaffold`") == true)
        for flag in ["--product-name", "--team-id", "--marketing-version", "--bundle-identifier"] {
            #expect(error?.message.contains(flag) == true)
        }
    }

    private func versionProbe(_ extra: [String: String], plist: [String: String]?) throws -> String {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("plist-version-\(UUID())")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("App"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var settings = ["WRAPPER_EXTENSION": "app", "PRODUCT_NAME": "Legacy", "DEVELOPMENT_TEAM": "T",
                        "PRODUCT_BUNDLE_IDENTIFIER": "com.example", "SRCROOT": root.path]
        if let plist {
            try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
                .write(to: root.appendingPathComponent("App/Info.plist"))
            settings["INFOPLIST_FILE"] = "App/Info.plist"
        }
        settings.merge(extra) { _, new in new }
        let json = String(decoding: try JSONSerialization.data(withJSONObject: [["buildSettings": settings]]), as: UTF8.self)
        return try XcodeBuildIdentityProbe.identity(fromShowBuildSettingsJSON: json).marketingVersion
    }

    @Test("without MARKETING_VERSION the version comes from Info.plist")
    func infoPlistVersion() throws {
        #expect(try versionProbe([:], plist: ["CFBundleShortVersionString": "2.3"]) == "2.3")
        #expect(try versionProbe(["APP_VERSION": "4.1"], plist: ["CFBundleShortVersionString": "$(APP_VERSION)"]) == "4.1")
        #expect(try versionProbe(["MARKETING_VERSION": "6.0"], plist: ["CFBundleShortVersionString": "2.3"]) == "6.0")
    }

    @Test("an embedded extension without MARKETING_VERSION reads its Info.plist too")
    func extensionInfoPlistVersion() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("plist-appex-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try PropertyListSerialization.data(fromPropertyList: ["CFBundleShortVersionString": "2.3"], format: .xml, options: 0)
            .write(to: root.appendingPathComponent("Widget-Info.plist"))
        let entries: [[String: Any]] = [
            ["buildSettings": ["WRAPPER_EXTENSION": "app", "PRODUCT_NAME": "Legacy", "DEVELOPMENT_TEAM": "T",
                               "MARKETING_VERSION": "2.3", "PRODUCT_BUNDLE_IDENTIFIER": "com.example"]],
            ["target": "Widget", "buildSettings": ["WRAPPER_EXTENSION": "appex", "PRODUCT_BUNDLE_IDENTIFIER": "com.example.widget",
                                                   "SRCROOT": root.path, "INFOPLIST_FILE": "Widget-Info.plist"]],
        ]
        let json = String(decoding: try JSONSerialization.data(withJSONObject: entries), as: UTF8.self)
        #expect(try XcodeBuildIdentityProbe.identity(fromShowBuildSettingsJSON: json).embeddedTargets.map(\.marketingVersion) == ["2.3"])
    }

    @Test("an unresolved or absent Info.plist version still refuses and says which", arguments: [
        (["CFBundleShortVersionString": "$(MARKETING_VERSION)"], "CFBundleShortVersionString \"$(MARKETING_VERSION)\" contains a build-setting reference"),
        (["CFBundleShortVersionString": "$(APP_VERSION:default=1.0)"], "reference that could not be resolved"),
        ([:], "its Info.plist has no CFBundleShortVersionString."),
    ])
    func infoPlistVersionMissing(plist: [String: String], reason: String) {
        let error = #expect(throws: OpsError.self) { try versionProbe([:], plist: plist) }
        #expect(error?.message.contains(reason) == true)
        #expect(plist.isEmpty || error?.message.contains("has no CFBundleShortVersionString") == false)
    }
}

@Suite("CLI command surface is frozen")
struct CommandSurfaceTests {
    /// A registration nothing asserts could be deleted unnoticed.
    @Test("pellar exposes exactly the documented subcommands")
    func releaseSubcommands() {
        let names = PellarCommand.configuration.subcommands
            .map { $0.configuration.commandName ?? "\($0)" }
            .sorted()
        #expect(names == [
            "ads", "api", "app-store-versions", "apps", "artifacts", "aso", "asset-library", "assets", "beta-descriptions", "beta-groups", "beta-review", "builds", "commands", "completion",
            "custom-product-pages", "doctor", "experiments", "feedback", "guide", "init", "market", "phased-releases", "plan",
            "ppo-promotions", "product-pages", "product-review", "profiles", "projects", "release", "release-records", "reports", "retention-messages", "run", "sandbox-testers", "settings", "skill", "subscriptions", "tags", "territories", "uninstall", "version", "versions",
        ])
    }

    @Test("feedback exposes exactly the documented subcommands")
    func feedbackSubcommands() {
        let names = FeedbackCommand.configuration.subcommands
            .map { $0.configuration.commandName ?? "\($0)" }
            .sorted()
        #expect(names == ["crashes", "reviews", "screenshots"])
    }

    @Test("plan exposes exactly the documented subcommands")
    func planSubcommands() {
        let names = PlanCommand.configuration.subcommands
            .map { $0.configuration.commandName ?? "\($0)" }
            .sorted()
        #expect(names == ["create", "scaffold", "setup-review-logins", "show", "validate"])
    }

    @Test("app-store-versions exposes exactly the documented subcommands")
    func appStoreVersionsSubcommands() {
        let names = AppStoreVersionsCommand.configuration.subcommands
            .map { $0.configuration.commandName ?? "\($0)" }
            .sorted()
        #expect(names == ["list", "prepare-draft", "review-submissions", "screenshots", "store-copy"])
    }

    @Test("run exposes exactly the documented subcommands")
    func runSubcommands() {
        let names = RunCommand.configuration.subcommands
            .map { $0.configuration.commandName ?? "\($0)" }
            .sorted()
        #expect(names == [
            "authorization-template", "authorization-validate", "cancel-prepared", "reconcile", "recover-beta-copy",
            "recover-export", "resume", "start", "status",
        ])
    }
}
