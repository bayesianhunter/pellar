import PellarASC
import PellarCore
import PellarExecution
import Foundation
import Testing
@testable import PellarCLI

private actor PreparationRunner: CommandRunning {
    static let commit = String(repeating: "a", count: 40)
    let dirty: Bool
    let marketingVersion: String
    let build: String
    private(set) var probes = 0

    init(dirty: Bool = false, marketingVersion: String = "2.0", build: String = "8") { self.dirty = dirty; self.marketingVersion = marketingVersion; self.build = build }

    func run(_ spec: CommandSpec) async -> CommandResult {
        let output: String
        if spec.arguments.contains("-showBuildSettings") {
            probes += 1
            output = #"[{"buildSettings":{"WRAPPER_EXTENSION":"app","PRODUCT_NAME":"Example","DEVELOPMENT_TEAM":"TEAM123456","MARKETING_VERSION":"2.0","PRODUCT_BUNDLE_IDENTIFIER":"com.example.Third"}}]"#.replacingOccurrences(of: #""MARKETING_VERSION":"2.0""#, with: #""MARKETING_VERSION":"\#(marketingVersion)""#).replacingOccurrences(of: "\"WRAPPER_EXTENSION\"", with: "\"CURRENT_PROJECT_VERSION\":\"\(build)\",\"WRAPPER_EXTENSION\"")
        } else if spec.arguments.contains("get-url") {
            output = "https://github.com/example/third.git"
        } else if spec.arguments.contains("rev-parse") {
            output = Self.commit
        } else {
            #expect(spec.arguments.contains("status"))
            output = dirty ? " M Changed.swift" : ""
        }
        return CommandResult(standardOutput: output, exitCode: 0,
                             durationMilliseconds: 1, terminationReason: .exited)
    }
}

private actor PreparationTransport: ASCTransporting {
    let wrongApp: Bool
    let trainBuilds: [String]
    private(set) var requests: [ASCRequest] = []

    init(wrongApp: Bool = false, trainBuilds: [String] = ["7"]) {
        self.wrongApp = wrongApp; self.trainBuilds = trainBuilds
    }

    /// Storefront fixture: two locales, full copy, one
    /// screenshot set each. Synthetic copy and IDs.
    private func copySource(_ request: ASCRequest) -> String? {
        switch request.path {
        case "/v1/apps/app/appStoreVersions":
            #expect(request.query["filter[versionString]"] == "1.9.0")
            return #"{"data":[{"type":"appStoreVersions","id":"v190","attributes":{"versionString":"1.9.0","platform":"IOS","appVersionState":"READY_FOR_DISTRIBUTION"}}]}"#
        case "/v1/appStoreVersions/v190/appStoreVersionLocalizations":
            return #"{"data":[{"type":"appStoreVersionLocalizations","id":"loc-zh","attributes":{"locale":"zh-Hans","description":"中文描述","keywords":"关键词","promotionalText":"推广","supportUrl":"https://example.com/zh/support","marketingUrl":"https://example.com/zh","whatsNew":"旧版本说明"}},{"type":"appStoreVersionLocalizations","id":"loc-en","attributes":{"locale":"en-US","description":"English description","keywords":"one,two","promotionalText":"Promo","supportUrl":"https://example.com/support","marketingUrl":"https://example.com","whatsNew":"Old notes"}}]}"#
        case "/v1/appStoreVersionLocalizations/loc-en/appScreenshotSets", "/v1/appStoreVersionLocalizations/loc-zh/appScreenshotSets":
            let id = request.path.contains("loc-en") ? "set-en" : "set-zh"
            return "{\"data\":[{\"type\":\"appScreenshotSets\",\"id\":\"\(id)\",\"attributes\":{\"screenshotDisplayType\":\"APP_IPHONE_67\"}}]}"
        case "/v1/appScreenshotSets/set-en/appScreenshots", "/v1/appScreenshotSets/set-zh/appScreenshots":
            // Apple keeps one asset in one set, so each set has its own IDs.
            let set = request.path.contains("set-en") ? "en" : "zh"
            return "{\"data\":[{\"type\":\"appScreenshots\",\"id\":\"shot-\(set)-1\",\"attributes\":{\"fileName\":\"1.png\"}},{\"type\":\"appScreenshots\",\"id\":\"shot-\(set)-2\",\"attributes\":{\"fileName\":\"2.png\"}}]}"
        case "/v1/appStoreVersionLocalizations/loc-en/appPreviewSets", "/v1/appStoreVersionLocalizations/loc-zh/appPreviewSets":
            return #"{"data":[]}"#
        default: return nil
        }
    }

    func send(_ request: ASCRequest) async throws -> ASCResponse {
        requests.append(request)
        #expect(request.method == "GET")
        let body: String
        switch request.path {
        case "/v1/apps/app":
            let bundle = wrongApp ? "com.example.Other" : "com.example.Third"
            body = "{\"data\":{\"type\":\"apps\",\"id\":\"app\",\"attributes\":{\"bundleId\":\"\(bundle)\"}}}"
        case "/v1/builds":
            #expect(request.query["filter[preReleaseVersion.version]"] == "2.0")
            #expect(request.query["filter[app]"] == "app")
            body = "{\"data\":[" + trainBuilds.map {
                "{\"type\":\"builds\",\"id\":\"build-\($0)\",\"attributes\":{\"version\":\"\($0)\"}}"
            }.joined(separator: ",") + "]}"
        case "/v1/apps/app/betaGroups":
            body = #"{"data":[{"type":"betaGroups","id":"internal","attributes":{"isInternalGroup":true,"hasAccessToAllBuilds":true}},{"type":"betaGroups","id":"external","attributes":{"isInternalGroup":false,"hasAccessToAllBuilds":false}}]}"#
        case "/v1/apps/app/betaAppReviewDetail":
            body = #"{"data":{"type":"betaAppReviewDetails","id":"review","attributes":{"contactFirstName":"Test","contactLastName":"Owner","contactEmail":"owner@example.com","contactPhone":"+12025550123","demoAccountRequired":false,"notes":"Existing review notes"}}}"#
        default:
            guard let copied = copySource(request) else {
                throw OpsError(code: .internalError, message: "Unexpected preparation request: \(request.path)")
            }
            body = copied
        }
        return ASCResponse(statusCode: 200, body: Data(body.utf8))
    }
}

@Suite("shared release preparation")
struct ReleasePreparationTests {
    private func directory() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("pellar-preparation-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    @Test("both CLI entries share preparation without a file handoff",
          arguments: ["internal", "external", "app-store"])
    func sharedPreparation(mode: String) async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let container = XcodeContainer(kind: .project, path: root.appendingPathComponent("Example.xcodeproj").path)
        try FileManager.default.createDirectory(atPath: container.path, withIntermediateDirectories: true)
        let output = root.appendingPathComponent("output").path
        let copy = root.appendingPathComponent("copy.txt")
        try "Exact localized copy\nSecond line.".write(to: copy, atomically: true, encoding: .utf8)
        let descriptor = try JSONDecoder().decode(ReleaseProjectDescriptor.self, from: Data(#"{"schemaVersion":"pellar/1.0.0","id":"third","repository":{"host":"github.com","path":"example/third"},"xcode":{"kind":"project","path":"Example.xcodeproj","scheme":"Example","configuration":"Release"},"expectedBundleIdentifier":"com.example.Third","expectedTeamID":"TEAM123456","sourcePolicy":"AGENTS.md","releaseEnabled":false}"#.utf8))
        var intentFlags = ["--group", mode == "external" ? "external" : "internal"]
        if mode == "external" {
            intentFlags += ["--beta-review", "submit", "--what-to-test", "en-US=\(copy.path)"]
        } else if mode == "app-store" {
            intentFlags += ["--export-compliance", "false", "--whats-new", "en-US=\(copy.path)"]
        }
        let low = try PlanScaffoldCommand.parse([
            "--app", "app", "--scheme", "Example", "--project-directory", root.path,
            "--project-path", container.path, "--output-directory", output,
        ] + intentFlags + (mode == "app-store"
            ? ["--metadata-authoring", "enabled", "--app-store-submission", "submit"] : []))
        let high = try ReleaseIntentCommand.parse([
            "--project", "third", "--channel", mode == "app-store" ? "app-store" : "testflight",
        ] + intentFlags)
        let runner = PreparationRunner(build: mode == "app-store" ? "1" : "8")
        let transport = PreparationTransport(trainBuilds: mode == "app-store" ? [] : ["7"])
        let client = ASCClient(transport: transport)
        let scaffold = try await low.preparation.prepare(runner: runner, makeClient: { client })
        let release = try await high.preparation(
            app: "app", target: descriptor, worktree: root.path, container: container, output: output
        ).prepare(runner: runner, observedIdentity: .init(
            productName: "Example", teamID: "TEAM123456", marketingVersion: "2.0",
            bundleIdentifier: "com.example.Third", buildNumber: mode == "app-store" ? "1" : "8"), makeClient: { client })

        #expect(await runner.probes == 1) // High-level identity must not trigger a second probe.
        #expect(!FileManager.default.fileExists(atPath: output))
        var first = try CanonicalJSON.object(from: scaffold.draft)
        var second = try CanonicalJSON.object(from: release.draft)
        first.removeValue(forKey: "createdAt")
        second.removeValue(forKey: "createdAt")
        #expect(first == second)
        #expect(release.draft.source.commit == PreparationRunner.commit)
        #expect(release.draft.release.build == (mode == "app-store" ? "1" : "8"))
        #expect(release.inputs.identitySource == .probed)

        // The in-memory draft must seal exactly the same plan as the draft written to disk.
        let direct = try ReleasePlanFactory.create(from: release.draft)
        try release.writeFiles()
        let persisted = try ReleasePlanFile.readDraft(at: URL(fileURLWithPath: release.inputs.draftPath))
        #expect(persisted == release.draft)
        #expect(try Data(contentsOf: URL(fileURLWithPath: release.inputs.draftPath)) == CanonicalJSON.data(for: ReleasePlanDraft(sealed: direct)))
        #expect(try ArtifactHashing.sha256(of: URL(fileURLWithPath: release.inputs.exportOptionsPath)) == direct.export.generatedOptionsSHA256)
        #expect(try ReleasePlanFactory.create(from: persisted).planHash == direct.planHash)
        let permissions = try FileManager.default.attributesOfItem(atPath: release.inputs.draftPath)
        #expect((permissions[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        let options = try PropertyListSerialization.propertyList(
            from: Data(contentsOf: URL(fileURLWithPath: release.inputs.exportOptionsPath)),
            options: [], format: nil) as? [String: Any]
        #expect(options?["manageAppVersionAndBuildNumber"] as? Bool == false)
        #expect(options?["teamID"] as? String == "TEAM123456")
    }

    @Test("preparation preserves occupied paths and shared directory permissions",
          arguments: ["draft", "options", "dangling-link", "shared", "interrupted"])
    func protectsExistingOutputs(_ scenario: String) async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let output = root.appendingPathComponent("output")
        let request = ReleasePreparation(app: "app", scheme: "Example", projectDirectory: root.path,
                                        outputDirectory: output.path)
        let prepared = try await request.prepare(runner: PreparationRunner(), observedIdentity: XcodeIdentity(
            productName: "Example", teamID: "TEAM123456", marketingVersion: "2.0",
            bundleIdentifier: "com.example.Third", buildNumber: "8"),
            makeClient: { ASCClient(transport: PreparationTransport()) })
        let fm = FileManager.default
        let mode = scenario == "shared" ? 0o750 : 0o700
        try fm.createDirectory(at: output, withIntermediateDirectories: false, attributes: [.posixPermissions: mode])
        let draft = URL(fileURLWithPath: prepared.inputs.draftPath)
        let options = URL(fileURLWithPath: prepared.inputs.exportOptionsPath)
        let userBytes = Data("user content".utf8)
        switch scenario {
        case "interrupted":
            #expect(try SecureLocalFile.publishPrivate(prepared.inputs.exportOptionsBytes, at: options.path, replacingExisting: false))
            try prepared.writeFiles()
            #expect(try ReleasePlanFile.readDraft(at: draft) == prepared.draft)
            return
        case "draft": try userBytes.write(to: draft)
        case "options": try userBytes.write(to: options)
        case "dangling-link": try fm.createSymbolicLink(atPath: options.path, withDestinationPath: root.appendingPathComponent("missing").path)
        default: break
        }
        let before = try fm.contentsOfDirectory(atPath: output.path)
        #expect(throws: OpsError.self) { try prepared.writeFiles() }
        #expect(try fm.contentsOfDirectory(atPath: output.path) == before)
        #expect(try (fm.attributesOfItem(atPath: output.path)[.posixPermissions] as? NSNumber)?.intValue == mode)
        if scenario == "draft" { #expect(try Data(contentsOf: draft) == userBytes) }
        if scenario == "options" { #expect(try Data(contentsOf: options) == userBytes) }
        if scenario == "dangling-link" {
            #expect(try fm.destinationOfSymbolicLink(atPath: options.path) == root.appendingPathComponent("missing").path)
        }
    }

    @Test("release preparation selects ASC max plus one with source build one")
    func unchangedSourceBuild() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let request = ReleasePreparation(app: "app", scheme: "Example", projectDirectory: root.path,
            outputDirectory: root.appendingPathComponent("output").path, requireSourceMarketingVersion: true)
        let observed = XcodeIdentity(productName: "Example", teamID: "TEAM123456", marketingVersion: "2.0",
            bundleIdentifier: "com.example.Third", buildNumber: "1")
        let prepared = try await request.prepare(runner: PreparationRunner(), observedIdentity: observed,
            makeClient: { ASCClient(transport: PreparationTransport()) })
        #expect(prepared.draft.release.build == "8")
        #expect(!FileManager.default.fileExists(atPath: request.outputDirectory))
    }

    @Test("source marketing version mismatch or fixed Info.plist CFBundleVersion blocks preparation before creating outputs")
    func sourceArchiveIssuesBlockPreparation() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let mismatchRequest = ReleasePreparation(app: "app", scheme: "Example", projectDirectory: root.path,
            outputDirectory: root.appendingPathComponent("output-version").path, marketingVersion: "2.0", requireSourceMarketingVersion: true)
        let wrongVersion = XcodeIdentity(productName: "Example", teamID: "TEAM123456", marketingVersion: "1.9",
            bundleIdentifier: "com.example.Third", buildNumber: "1")
        await #expect {
            _ = try await mismatchRequest.prepare(runner: PreparationRunner(), observedIdentity: wrongVersion,
                makeClient: { ASCClient(transport: PreparationTransport()) })
        } throws: { ($0 as? OpsError)?.details?["sourceMarketingVersion"] == .string("1.9") }
        #expect(!FileManager.default.fileExists(atPath: mismatchRequest.outputDirectory))

        let fixedBuildRequest = ReleasePreparation(app: "app", scheme: "Example", projectDirectory: root.path,
            outputDirectory: root.appendingPathComponent("output-build").path, requireSourceMarketingVersion: true)
        let fixedBuild = XcodeIdentity(productName: "Example", teamID: "TEAM123456", marketingVersion: "2.0",
            bundleIdentifier: "com.example.Third", buildNumber: "1",
            buildVersionIssue: "Info.plist CFBundleVersion is \"1\" instead of \"$(CURRENT_PROJECT_VERSION)\"")
        await #expect {
            _ = try await fixedBuildRequest.prepare(runner: PreparationRunner(), observedIdentity: fixedBuild,
                makeClient: { ASCClient(transport: PreparationTransport()) })
        } throws: { ($0 as? OpsError)?.message.contains("$(CURRENT_PROJECT_VERSION)") == true }
        #expect(!FileManager.default.fileExists(atPath: fixedBuildRequest.outputDirectory))
    }

    @Test("a dirty checkout stops before the Xcode probe or credential loading")
    func dirtyCheckout() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let request = ReleasePreparation(app: "app", scheme: "Example",
            projectDirectory: root.path, outputDirectory: root.appendingPathComponent("output").path)
        let runner = PreparationRunner(dirty: true)
        await #expect {
            _ = try await request.prepare(runner: runner, makeClient: {
                Issue.record("Credentials must not be loaded for a dirty checkout")
                throw OpsError(code: .internalError, message: "Unexpected credential loading")
            })
        } throws: { ($0 as? OpsError)?.message.contains("working tree is dirty") == true }
        #expect(await runner.probes == 0)
        #expect(!FileManager.default.fileExists(atPath: request.outputDirectory))
    }

    @Test("a mismatched ASC app cannot produce any preparation files")
    func wrongApp() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let request = ReleasePreparation(app: "app", scheme: "Example",
            projectDirectory: root.path, outputDirectory: root.appendingPathComponent("output").path)
        await #expect {
            _ = try await request.prepare(runner: PreparationRunner(), observedIdentity: .init(
                productName: "Example", teamID: "TEAM123456", marketingVersion: "2.0",
                bundleIdentifier: "com.example.Third"), makeClient: {
                    ASCClient(transport: PreparationTransport(wrongApp: true))
                })
        } throws: { ($0 as? OpsError)?.code == .remoteStateError }
        #expect(!FileManager.default.fileExists(atPath: request.outputDirectory))
    }

    // MARK: App Store prepare after a TestFlight run

    private func appStorePreparation(root: URL, copyForwardFrom: String? = nil) throws -> ReleasePreparation {
        let copy = root.appendingPathComponent("notes.txt")
        try "New 2.0 notes".write(to: copy, atomically: true, encoding: .utf8)
        var request = ReleasePreparation(app: "app", scheme: "Example",
            projectDirectory: root.path, outputDirectory: root.appendingPathComponent("output").path)
        request.metadataAuthoring = "enabled"
        request.appStoreSubmission = "submit"
        request.exportCompliance = "false"
        request.whatsNew = ["en-US=\(copy.path)"]
        request.copyForwardFrom = copyForwardFrom
        return request
    }
    private let identity = XcodeIdentity(productName: "Example", teamID: "TEAM123456",
        marketingVersion: "2.0", bundleIdentifier: "com.example.Third")
    private func predecessor(build: String = "7") -> ResolvedPromotionPredecessor {
        .init(predecessor: .init(planHash: String(repeating: "a", count: 64),
            runID: "11111111-2222-3333-4444-555555555555", stepID: "wait-for-build-processing",
            evidenceSHA256: String(repeating: "c", count: 64), buildUploadID: "upload-7", buildID: "build-7",
            artifactSHA256: String(repeating: "d", count: 64)), appID: "app",
            repository: try! RepositoryIdentity(host: "github.com", path: "example/third"), marketingVersion: "2.0", build: build)
    }

    @Test("App Store prepare never mints max+1 when the train already holds the verified build")
    func appStoreDoesNotMintNextBuild() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let request = try appStorePreparation(root: root)
        await #expect {
            _ = try await request.prepare(runner: PreparationRunner(), observedIdentity: identity,
                makeClient: { ASCClient(transport: PreparationTransport(trainBuilds: ["6", "7"])) })
        } throws: { ($0 as? OpsError)?.code == .configurationError }
        #expect(!FileManager.default.fileExists(atPath: request.outputDirectory))
    }

    @Test("with the TestFlight run as predecessor, prepare seals its build and composes no archive or upload")
    func appStoreAdoptsPredecessorBuild() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let resolved = predecessor()
        let prepared = try await appStorePreparation(root: root).prepare(runner: PreparationRunner(),
            observedIdentity: identity, predecessor: resolved,
            makeClient: { ASCClient(transport: PreparationTransport(trainBuilds: ["6", "7"])) })
        #expect(prepared.draft.release.build == "7")
        let plan = try ReleasePlanFactory.create(from: prepared.draft, predecessor: resolved.predecessor)
        try resolved.verify(matches: plan)
        #expect(plan.steps.first?.kind == .adoptPredecessorBuild)
        #expect(!plan.steps.contains { [.archive, .export, .upload].contains($0.kind) })
        #expect(plan.steps.contains { $0.kind == .submitAppStoreReview })
        // A predecessor for another build of this train is not silently swapped.
        await #expect(throws: OpsError.self) {
            _ = try await self.appStorePreparation(root: root).prepare(runner: PreparationRunner(),
                observedIdentity: self.identity, predecessor: self.predecessor(build: "9"),
                makeClient: { ASCClient(transport: PreparationTransport(trainBuilds: ["6", "7"])) })
        }
    }

    @Test("--copy-forward-from seals every copy field of every source locale; stated notes win")
    func copyForwardSealsFullCopy() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let prepared = try await appStorePreparation(root: root, copyForwardFrom: "1.9.0").prepare(
            runner: PreparationRunner(), observedIdentity: identity, predecessor: predecessor(),
            makeClient: { ASCClient(transport: PreparationTransport(trainBuilds: ["7"])) })
        let localizations = prepared.draft.appStore.localizations
        #expect(localizations.map(\.locale) == ["en-US", "zh-Hans"])
        #expect(prepared.draft.appStore.readiness.requiredLocales == ["en-US", "zh-Hans"])
        let english = try #require(localizations.first { $0.locale == "en-US" })
        #expect(english == .init(locale: "en-US", whatsNew: "New 2.0 notes", description: "English description",
            keywords: "one,two", promotionalText: "Promo", supportURL: "https://example.com/support",
            marketingURL: "https://example.com"))
        let chinese = try #require(localizations.first { $0.locale == "zh-Hans" })
        #expect(chinese.description == "中文描述" && chinese.whatsNew == "旧版本说明" && chinese.marketingURL == "https://example.com/zh")
        // The screenshot sets read are sealed into the plan itself,
        // per locale and display type, in storefront order.
        let plan = try ReleasePlanFactory.create(from: prepared.draft, predecessor: predecessor().predecessor)
        let copied = try #require(plan.appStore.copyForward)
        #expect(copied.sourceVersion == "1.9.0" && copied.sourceVersionID == "v190" && copied.previewSets.isEmpty)
        #expect(copied.screenshotSets == ["en-US", "zh-Hans"].map { locale in
            let set = locale == "en-US" ? "en" : "zh"
            return .init(locale: locale, displayType: "APP_IPHONE_67",
                assets: [.init(id: "shot-\(set)-1", fileName: "1.png"), .init(id: "shot-\(set)-2", fileName: "2.png")])
        })
        #expect(try ReleasePlanFile.decodePlan(CanonicalJSON.data(for: plan)) == plan)
    }
}


extension ReleasePreparationTests {
    @Test("selecting an exact online build prepares submission without predecessor files or local artifact steps")
    func appStoreSelectsExistingBuild() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let selected = RemoteBuildReference(buildID: "selected-build-7", appID: "app", bundleIdentifier: identity.bundleIdentifier,
            marketingVersion: "2.0", build: "7", platform: "IOS", uploadedDate: "2026-11-05T00:00:00Z")
        let request = try appStorePreparation(root: root)
        let prepared = try await request.prepare(runner: PreparationRunner(), observedIdentity: identity,
            remoteBuild: selected, makeClient: { ASCClient(transport: PreparationTransport(trainBuilds: ["6", "7", "8"])) })
        #expect(prepared.draft.release.build == "7")
        #expect(prepared.draft.testFlight.groups.isEmpty)
        let plan = try ReleasePlanFactory.create(from: prepared.draft, predecessor: nil, remoteBuild: selected)
        let target = try JSONDecoder().decode(ReleaseProjectDescriptor.self, from: Data(#"{"schemaVersion":"pellar/1.0.0","id":"third","repository":{"host":"github.com","path":"example/third"},"xcode":{"kind":"project","path":"Example.xcodeproj","scheme":"Example","configuration":"Release"},"expectedBundleIdentifier":"com.example.Third","expectedTeamID":"TEAM123456","sourcePolicy":"AGENTS.md","releaseEnabled":true}"#.utf8))
        let localRunner = PreparationRunner(marketingVersion: "3.0")
        try await ReleaseIntentCommand.validateLocalBuildForResume(plan: plan, target: target, runner: localRunner,
            worktree: root.path, container: .init(kind: .project, path: root.path + "/Example.xcodeproj"))
        #expect(await localRunner.probes == 0)
        await #expect(throws: OpsError.self) {
            try await ReleaseIntentCommand.validateLocalBuildForResume(plan: ReviewLoginSetupTests.plan(demoAccount: false), target: target,
                runner: localRunner, worktree: root.path, container: .init(kind: .project, path: root.path + "/Example.xcodeproj"))
        }
        #expect(await localRunner.probes == 1)
        #expect(plan.steps.first?.kind == .adoptRemoteBuild)
        #expect(!plan.steps.contains { [.archive, .export, .validateArtifact, .upload].contains($0.kind) })
        #expect(!FileManager.default.fileExists(atPath: request.outputDirectory))
        let journal = try ReleaseJournalStore(url: root.appendingPathComponent("template-journal.jsonl"))
            .start(plan: plan, runID: UUID().uuidString.lowercased(), at: Date())
        let template = try ReleaseAuthorizationTemplate.make(plan: plan, journal: journal)
        guard case .array(let authorizations)? = template["authorizations"] else { Issue.record("Missing authorization template"); return }
        for authorization in authorizations {
            guard case .object(let entry) = authorization, case .array(let fields)? = entry["requiredReviewFields"] else { Issue.record("Missing required fields"); continue }
            #expect(!fields.contains("binding.buildUploadID"), "Remote selection cannot require an upload record that was never observed.")
        }
    }
}
