import Darwin
import Foundation
import PellarASC
import PellarCore
import PellarExecution
@testable import PellarCLI
import Testing

private struct ConfigureRunner: CommandRunning {
    let checkout: String
    var team = "ABCDEFGHIJ"
    var repository = "example/application"
    var tags = ""
    func run(_ spec: CommandSpec) async -> CommandResult {
        let value: String
        if spec.arguments.contains("--show-toplevel") { value = checkout }
        else if spec.arguments.contains("get-url") { value = "git@github.com:" + repository + ".git" }
        else if spec.arguments.contains("HEAD") { value = String(repeating: "a", count: 40) }
        else if spec.arguments.contains("for-each-ref") && spec.arguments.last == "refs/tags" { value = tags }
        else if spec.arguments.contains("-showBuildSettings") {
            value = """
                [{"buildSettings":{"WRAPPER_EXTENSION":"app","PRODUCT_NAME":"Application",
                "DEVELOPMENT_TEAM":"\(team)","MARKETING_VERSION":"1.0",
                "PRODUCT_BUNDLE_IDENTIFIER":"com.example.application"}}]
                """
        } else {
            Issue.record("Unexpected command in project configuration")
            return .init(exitCode: 1, durationMilliseconds: 0, terminationReason: .exited)
        }
        return .init(standardOutput: value, exitCode: 0, durationMilliseconds: 0, terminationReason: .exited)
    }
}

private struct ConfigureWire: ASCTransporting {
    var bundle = "com.example.application"
    func send(_ request: ASCRequest) async throws -> ASCResponse {
        #expect(request.method == "GET")
        let app = #"{"type":"apps","id":"12345","attributes":{"bundleId":"\#(bundle)"}}"#
        let data = request.path == "/v1/apps" ? "[" + app + "]" : app
        return .init(statusCode: 200, body: Data(("{\"data\":" + data + "}").utf8))
    }
}

private struct ConfigureFixture {
    let root: URL
    /// Leave the registry and configuration to their defaults under HOME.
    var defaults = false
    var checkout: String { root.path + "/checkout" }
    var registry: String { defaults ? root.path + "/.config/pellar/projects" : root.path + "/registry" }
    var path: String { registry + "/application.json" }
    var environment: [String: String] {
        defaults ? ["HOME": root.path] : ["HOME": root.path, "PELLAR_CONFIG": root.path + "/config.json"]
    }
    var base: [String] {
        ["projects", "configure", "--project", "application", "--checkout", checkout] + (defaults ? [] : ["--registry-directory", registry])
    }
    init(schemes: [String] = ["Shipping"], defaults: Bool = false) throws {
        self.defaults = defaults
        root = FileManager.default.temporaryDirectory.appendingPathComponent("pellar-configure-\(UUID())").standardizedFileURL
        let directory = URL(fileURLWithPath: checkout + "/Applications/App.xcodeproj/xcshareddata/xcschemes")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for scheme in schemes {
            try Data("""
                <Scheme><BuildAction><BuildActionEntries><BuildActionEntry buildForArchiving="YES"/>
                </BuildActionEntries></BuildAction><ArchiveAction buildConfiguration="AppStore"/></Scheme>
                """.utf8).write(to: directory.appendingPathComponent(scheme + ".xcscheme"))
        }
    }
    func cleanup() { try? FileManager.default.removeItem(at: root) }
    func run(_ argv: [String], team: String = "ABCDEFGHIJ", bundle: String = "com.example.application",
             tags: String = "") async throws -> (Int32, Envelope) {
        let out = OutputLines()
        let code = await ASCOverrides.$environment.withValue(environment) {
            await ASCOverrides.$transport.withValue(ConfigureWire(bundle: bundle)) {
                await ProjectsConfigureCommand.$commandRunner.withValue(ConfigureRunner(checkout: checkout, team: team, tags: tags)) {
                    await CLIRunner.run(root: PellarCommand.self, toolName: "pellar",
                        arguments: (argv.first == "pellar" ? Array(argv.dropFirst()) : argv) + ["--json", "--non-interactive"],
                        channels: .init(out: out.append, err: { _ in }))
                }
            }
        }
        return (code, try JSONDecoder().decode(Envelope.self, from: Data(out.text.utf8)))
    }
    func create() async throws {
        let (code, _) = try await run(base + ["--online", "--write"])
        #expect(code == 0)
        #expect(FileManager.default.fileExists(atPath: path))
    }
    func object() throws -> [String: JSONValue] {
        guard case .object(let object) = try CanonicalJSON.value(from: Data(contentsOf: URL(fileURLWithPath: path))) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return object
    }
}

private func configureData(_ envelope: Envelope) throws -> [String: JSONValue] {
    guard case .object(let fields)? = envelope.data else { throw CocoaError(.fileReadCorruptFile) }
    return fields
}

private func configureSetup(_ envelope: Envelope) throws -> [String: JSONValue] {
    guard case .object(let setup)? = try configureData(envelope)["setup"] else { throw CocoaError(.fileReadCorruptFile) }
    return setup
}

private func configureAction(_ envelope: Envelope) throws -> [String: JSONValue] {
    guard case .object(let action)? = try configureSetup(envelope)["nextAction"] else { throw CocoaError(.fileReadCorruptFile) }
    return action
}

private func configureCommand(_ envelope: Envelope) throws -> [String] {
    guard case .array(let command)? = try configureAction(envelope)["command"] else { throw CocoaError(.fileReadCorruptFile) }
    return command.compactMap { if case .string(let value) = $0 { value } else { nil } }
}

@Suite("Unified project configuration")
struct ProjectsConfigureTests {
    @Test("release setup repairs reopen the same explicit registry through each configuration stage")
    func releaseRecoveryRegistry() async throws {
        let fixture = try ConfigureFixture(); defer { fixture.cleanup() }
        try await fixture.create()
        let prepare = ["release", "--project", "application", "--registry-directory", fixture.registry,
                       "--checkout", fixture.checkout, "--stage", "prepare", "--key-kind", "individual", "--key-id", "SAMPLEKEY1"]
        for section in ["crash-symbols", "completion"] {
            let (_, blocked) = try await fixture.run(prepare)
            guard case .object(let details)? = blocked.error?.details else { Issue.record("Missing setup repair"); return }
            let next: JSONValue?
            if case .object(let setup)? = details["setup"], case .object(let action)? = setup["nextAction"] {
                next = action["command"]
            } else { next = details["nextCommand"] }
            guard case .array(let values)? = next else { Issue.record("Missing configure command"); return }
            let command = values.compactMap { if case .string(let value) = $0 { value } else { nil } }
            #expect(command.contains(section) && command.contains(fixture.registry) && command.contains(fixture.checkout))
            #expect(command.contains("SAMPLEKEY1") && command.contains("--json") && command.contains("--non-interactive"))
            let (code, answer) = try await fixture.run(command)
            #expect(code == 0)
            #expect(try configureSetup(answer)["status"] == "needs_answer")
            if section == "crash-symbols" {
                let (saved, _) = try await fixture.run(command + ["--answer", "crash_symbols=none", "--write"])
                #expect(saved == 0)
            }
        }
    }

    @Test("uninstall recognizes the registry configuration writes by default and purges only Pellar's data")
    func uninstallPurgesDefaultRegistry() async throws {
        let fixture = try ConfigureFixture(defaults: true); defer { fixture.cleanup() }
        try await fixture.create()
        let staged = fixture.registry + "/.application.json." + UUID().uuidString.lowercased()
        let descriptor = try Data(contentsOf: URL(fileURLWithPath: fixture.path))
        #expect(FileManager.default.createFile(atPath: staged, contents: descriptor, attributes: [.posixPermissions: 0o600]))
        for purge in [false, true] {
            let out = OutputLines()
            let code = await ASCOverrides.$environment.withValue(fixture.environment) {
                await UninstallStorage.$removeReviewLogins.withValue({}) {
                    await CLIRunner.run(root: PellarCommand.self, toolName: "pellar", arguments: ["uninstall", "--json"] + (purge ? ["--purge"] : []),
                                        channels: .init(out: out.append, err: { _ in }))
                }
            }
            let envelope = try JSONDecoder().decode(Envelope.self, from: Data(out.text.utf8))
            guard case .object(let data)? = envelope.data else { Issue.record("Uninstall failed: \(envelope)"); return }
            #expect(code == 0 && data["unrecognized"] == .array([]) && data["purged"] == .bool(purge))
            #expect(FileManager.default.fileExists(atPath: fixture.path) == !purge)
        }
        #expect(!FileManager.default.fileExists(atPath: fixture.root.path + "/.config/pellar"))
        #expect(FileManager.default.fileExists(atPath: fixture.checkout + "/Applications/App.xcodeproj"))
    }

    @Test("first use lists no projects while a missing explicit registry is an error")
    func firstProjectList() async throws {
        let fixture = try ConfigureFixture(); defer { fixture.cleanup() }
        let (emptyCode, empty) = try await fixture.run(["projects", "list"])
        let data = try configureData(empty)
        #expect(emptyCode == 0 && data["items"] == .array([]) && data["tagSchemes"] == .object([:]))
        guard case .string(let hint)? = data["hint"] else { Issue.record("Missing first-use hint"); return }
        #expect(hint.contains("pellar init"))
        let (missingCode, missing) = try await fixture.run(["projects", "list", "--registry-directory", fixture.registry])
        #expect(missingCode == 78 && missing.error?.code == "configuration_error")
    }

    @Test("a missing Developer Team is the headline, and an unmatched explicit selection is named as such")
    func discoveryFailuresNameTheirCause() async throws {
        let fixture = try ConfigureFixture(); defer { fixture.cleanup() }
        let (teamCode, teamless) = try await fixture.run(fixture.base, team: "")
        #expect(teamCode == 78 && teamless.error?.message.hasPrefix(
            "No verified shared application scheme was found: Applications/App.xcodeproj: Shipping [AppStore]: xcodebuild did not report DEVELOPMENT_TEAM") == true)
        #expect(teamless.error?.message.contains("Signing & Capabilities") == true)
        let (schemeCode, unmatched) = try await fixture.run(fixture.base + ["--scheme", "Elsewhere"])
        #expect(schemeCode == 78 && unmatched.error?.message.hasPrefix("No verified Xcode candidate matches the given") == true)
    }

    @Test("preview creates no files and canonical creation preserves an unanswered provider choice")
    func previewAndCreate() async throws {
        let fixture = try ConfigureFixture(); defer { fixture.cleanup() }
        let (previewCode, preview) = try await fixture.run(fixture.base + ["--online"])
        #expect(previewCode == 0)
        #expect(try configureSetup(preview)["status"] == "ready")
        #expect(!FileManager.default.fileExists(atPath: fixture.registry))
        #expect(!FileManager.default.fileExists(atPath: fixture.root.path + "/setup-locks"))
        let (savedCode, saved) = try await fixture.run(configureCommand(preview))
        #expect(savedCode == 0)
        let object = try fixture.object()
        #expect(object["releaseEnabled"] == false && object["crashSymbols"] == nil)
        #expect(try configureData(saved)["configurationWritten"] == true)
        guard case .object(let canonical)? = try configureData(saved)["project"] else { Issue.record("missing project"); return }
        #expect(canonical["crashSymbols"] == nil && canonical["xcodeKind"] == nil)
        let roundTrip = try JSONDecoder().decode(ReleaseProjectDescriptor.self, from: CanonicalJSON.data(for: JSONValue.object(canonical)))
        #expect(!roundTrip.hasCrashSymbolsChoice)
        #expect(roundTrip.xcode.path == "Applications/App.xcodeproj")
        let mode = try FileManager.default.attributesOfItem(atPath: fixture.path)[.posixPermissions] as? NSNumber
        #expect(mode?.intValue == 0o600)
        #expect(!FileManager.default.fileExists(atPath: fixture.root.path + "/config.json"))
        let (completionCode, _) = try await fixture.run(fixture.base + ["--section", "completion", "--goal", "testflight",
            "--answer", "github_release=disabled", "--answer", "permission=report_only", "--write"])
        #expect(completionCode == 0)
        #expect(try fixture.object()["crashSymbols"] == nil)
    }

    @Test("returned candidate answer command creates the selected nested project without JSON editing")
    func candidateAnswerReentry() async throws {
        let fixture = try ConfigureFixture(schemes: ["Shipping", "Preview"]); defer { fixture.cleanup() }
        let (code, initial) = try await fixture.run(fixture.base + ["--online", "--write"])
        #expect(code == 0 && !FileManager.default.fileExists(atPath: fixture.path))
        let action = try configureAction(initial)
        guard case .array(let questions)? = action["questions"], case .object(let question)? = questions.first,
              case .array(let choices)? = question["options"], case .string(let selected)? = choices.first else {
            Issue.record("missing candidate choices"); return
        }
        #expect(question["id"] == "xcode_candidate")
        let (chosenCode, chosen) = try await fixture.run(configureCommand(initial) + ["--answer", "xcode_candidate=" + selected])
        #expect(chosenCode == 0 && FileManager.default.fileExists(atPath: fixture.path))
        #expect(try configureSetup(chosen)["status"] == "complete")
    }

    @Test("release hold questions accept returned answers and still require explicit local saving")
    func releaseAnswerReentry() async throws {
        let fixture = try ConfigureFixture(); defer { fixture.cleanup() }
        try await fixture.create()
        let (_, question) = try await fixture.run(fixture.base + ["--section", "release"])
        let (_, online) = try await fixture.run(configureCommand(question) + ["--answer", "release_enabled=true"])
        #expect(try fixture.object()["releaseEnabled"] == false)
        let (_, preview) = try await fixture.run(configureCommand(online))
        #expect(try fixture.object()["releaseEnabled"] == false)
        let (code, saved) = try await fixture.run(configureCommand(preview))
        #expect(code == 0)
        #expect(try fixture.object()["releaseEnabled"] == true)
        #expect(try configureData(saved)["remoteWrites"] == false)
        let before = try Data(contentsOf: URL(fileURLWithPath: fixture.path))
        let (conflict, _) = try await fixture.run(fixture.base + ["--section", "release", "--release-enabled", "false", "--answer", "release_enabled=true", "--write"])
        #expect(conflict == 64)
        #expect(try Data(contentsOf: URL(fileURLWithPath: fixture.path)) == before)
        let (hold, _) = try await fixture.run(["projects", "configure", "--project", "application", "--registry-directory", fixture.registry,
            "--section", "release", "--answer", "release_enabled=false", "--write"])
        #expect(hold == 0)
        #expect(try fixture.object()["releaseEnabled"] == false)
    }

    @Test("both configuration sections save the detected first tag choice", arguments: ["tags", "completion"])
    func tagSchemeChoice(section: String) async throws {
        let fixture = try ConfigureFixture(); defer { fixture.cleanup() }
        try await fixture.create()
        let history = ["2.0.0-beta1", "2.0.0-rc1", "2.0.0", "1.9.0-beta1", "1.9.0", "1.0.0"].joined(separator: "\n")
        let tags = fixture.base + ["--section", "tags"]
        let (previewCode, preview) = try await fixture.run(tags, tags: history)
        #expect(previewCode == 0)
        let questions = try configureAction(preview)["questions"]
        guard case .array(let items)? = questions, let question = items.first else { Issue.record("Missing questions"); return }
        guard case .object(let fields) = question, case .array(let options)? = fields["options"] else { Issue.record("Missing tag_scheme question"); return }
        #expect(fields["id"] == "tag_scheme" && options.first == "prerelease_chain" && options.count == 4)
        guard case .object(let summary)? = try configureData(preview)["tagScheme"] else { Issue.record("Missing tagScheme"); return }
        #expect(summary["scheme"] == "release_candidate" && summary["source"] == "default" && summary["recommended"] == "prerelease_chain")
        #expect(summary["suggestion"] != .null)
        #expect(try fixture.object()["tags"] == nil)

        let command = section == "tags" ? tags : fixture.base + ["--section", "completion", "--goal", "testflight",
            "--answer", "github_release=disabled", "--answer", "permission=report_only"]
        let (savedCode, _) = try await fixture.run(command + ["--answer", "tag_scheme=prerelease_chain", "--write"], tags: history)
        #expect(savedCode == 0)
        let saved = try ReleaseProjectRegistry.load(id: "application", from: fixture.registry)
        let policy = try #require(saved.tags)
        #expect(policy.scheme == .prereleaseChain && Array(policy.adoptedAt.keys) == ["testflightDistributed"])
        #expect(policy.testflightDistributed?.name == "{marketingVersion}-beta{n}" && policy.released?.name == "{marketingVersion}")
        #expect(policy.submittedForReview?.name == "{marketingVersion}-rc{n}")
        #expect(saved.followUp?.testflightDistributed == .reportOnly && saved.binding.tagMilestones.contains(.testflightDistributed))

        let (againCode, again) = try await fixture.run(tags, tags: history)
        let againStatus = try configureSetup(again)["status"]
        #expect(againCode == 0 && againStatus != "needs_answer")
        guard case .object(let after)? = try configureData(again)["tagScheme"] else { Issue.record("Missing tagScheme"); return }
        #expect(after["scheme"] == "prerelease_chain" && after["source"] == "project" && after["suggestion"] == .null)

        let (branchCode, _) = try await fixture.run(tags + ["--answer", "release_branches=release/*,hotfix/*", "--write"], tags: history)
        #expect(branchCode == 0)
        let branched = try #require(try ReleaseProjectRegistry.load(id: "application", from: fixture.registry).tags)
        #expect(branched.releaseBranches == ["release/*", "hotfix/*"] && branched.scheme == .prereleaseChain && branched.adoptedAt == policy.adoptedAt)
        #expect(branched.previousNames == policy.previousNames)

        let (invalidCode, _) = try await fixture.run(tags + ["--answer", "tag_scheme=custom", "--write"], tags: history)
        #expect(invalidCode != 0)

        let (showCode, shown) = try await fixture.run(["projects", "show", "application", "--registry-directory", fixture.registry])
        let shownData = try configureData(shown)
        guard case .object(let project)? = shownData["project"], case .object(let scheme)? = shownData["tagScheme"] else {
            Issue.record("Missing show fields"); return
        }
        #expect(showCode == 0 && project["tagScheme"] == nil && scheme["scheme"] == "prerelease_chain" && scheme["source"] == "project")
        let (listCode, listed) = try await fixture.run(["projects", "list", "--registry-directory", fixture.registry])
        guard case .object(let schemes)? = try configureData(listed)["tagSchemes"], case .object(let entry)? = schemes["application"] else {
            Issue.record("Missing list tag schemes"); return
        }
        #expect(listCode == 0 && entry["milestones"] == .array(["testflight_distributed", "submitted_for_review", "released"]))
    }

    @Test("the suggested naming applies to all preset templates on a project with an existing completion policy")
    func savesSuggestedTagNaming() async throws {
        let fixture = try ConfigureFixture()
        defer { fixture.cleanup() }
        try await fixture.create()
        var legacy = try fixture.object()
        legacy["completion"] = .object(["githubRelease": "disabled"])
        try CanonicalJSON.data(for: JSONValue.object(legacy)).write(to: URL(fileURLWithPath: fixture.path))
        let tags = fixture.base + ["--section", "tags"]
        let history = "2.0.0-beta1\n2.0.0-rc1\n2.0.0\nv2.1.0-rc.1"
        let (_, preview) = try await fixture.run(tags, tags: history)
        guard case .object(let summary)? = try configureData(preview)["tagScheme"],
              case .string(let suggestion)? = summary["suggestion"],
              let commandText = suggestion.components(separatedBy: "keep its convention with ").last?.components(separatedBy: ", or ").first else {
            Issue.record("Missing tag naming suggestion")
            return
        }
        let command = commandText.split(separator: " ").map(String.init)
        let registry = ["--registry-directory", fixture.registry]
        let (previewCode, proposed) = try await fixture.run(command.filter { $0 != "--write" } + registry)
        try #require(previewCode == 0)
        let (savedCode, saved) = try await fixture.run(command + registry)
        try #require(savedCode == 0)
        func tagNames(_ result: Envelope) throws -> [String: JSONValue] {
            guard case .object(let project)? = try configureData(result)["project"],
                  case .object(var tags)? = project["tags"] else { throw CocoaError(.fileReadCorruptFile) }
            tags.removeValue(forKey: "adoptedAt")
            return tags
        }
        #expect(try tagNames(proposed) == tagNames(saved))
        let policy = try #require(try ReleaseProjectRegistry.load(id: "application", from: fixture.registry).tags)
        #expect(policy.testflightDistributed?.name == "{marketingVersion}-beta{n}")
        #expect(policy.submittedForReview?.name == "{marketingVersion}-rc{n}")
        #expect(policy.released?.name == "{marketingVersion}")
        #expect(policy.previousNames == ["submittedForReview": ["v{marketingVersion}-rc.{n}"],
                                         "released": ["v{marketingVersion}"]])
    }

    @Test("completion can revoke every declared tag permission without choosing the scheme again",
          arguments: ["every_build", "prerelease_chain"])
    func revokeTagPermissions(scheme: String) async throws {
        let fixture = try ConfigureFixture()
        defer { fixture.cleanup() }
        try await fixture.create()
        let completion = fixture.base + ["--section", "completion", "--goal", "testflight",
            "--answer", "github_release=disabled", "--write"]
        let (save, _) = try await fixture.run(completion + ["--answer", "permission=act", "--answer", "tag_scheme=" + scheme])
        try #require(save == 0)
        let milestone: ReleaseAgentTask.Milestone = scheme == "every_build" ? .buildProcessed : .testflightDistributed
        let before = try ReleaseProjectRegistry.load(id: "application", from: fixture.registry)
        #expect(before.followUp?.permission(for: milestone) == .act)
        let (revoke, _) = try await fixture.run(completion + ["--answer", "permission=report_only"])
        try #require(revoke == 0)
        let after = try ReleaseProjectRegistry.load(id: "application", from: fixture.registry)
        #expect(after.tags == before.tags)
        #expect(after.followUp?.permission(for: milestone) == .reportOnly)
        let (unchanged, _) = try await fixture.run(fixture.base + ["--section", "tags",
            "--answer", "tag_scheme=" + scheme, "--write"])
        try #require(unchanged == 0)
        #expect(try ReleaseProjectRegistry.load(id: "application", from: fixture.registry).followUp == after.followUp)
    }

    @Test("saving tags from a null declaration preserves names already used by the effective policy")
    func adoptsFromNullPolicy() async throws {
        let fixture = try ConfigureFixture()
        defer { fixture.cleanup() }
        try await fixture.create()
        var legacy = try fixture.object()
        legacy["tags"] = .null
        legacy["completion"] = .object(["githubRelease": "disabled"])
        try CanonicalJSON.data(for: JSONValue.object(legacy)).write(to: URL(fileURLWithPath: fixture.path))
        let tags = fixture.base + ["--section", "tags"]
        let (preview, envelope) = try await fixture.run(tags)
        try #require(preview == 0)
        #expect(try configureAction(envelope)["questions"] != nil)
        let (saved, _) = try await fixture.run(tags + ["--answer", "tag_scheme=prerelease_chain", "--write"],
            tags: "1.0.0\nv2.0.0-rc.1")
        try #require(saved == 0)
        let policy = try #require(try ReleaseProjectRegistry.load(id: "application", from: fixture.registry).tags)
        #expect(policy.submittedForReview == ReleaseTagPolicy.defaultPolicy.submittedForReview)
        #expect(policy.released == ReleaseTagPolicy.defaultPolicy.released)
        #expect(policy.testflightDistributed?.name == "v{marketingVersion}-beta.{n}")
        #expect(Set(policy.adoptedAt.keys) == ["testflightDistributed"])
    }

    @Test("none and completion answers reenter the actual CLI and unrelated sections preserve field presence")
    func policyAnswerReentry() async throws {
        let fixture = try ConfigureFixture(); defer { fixture.cleanup() }
        try await fixture.create()
        let (_, question) = try await fixture.run(fixture.base + ["--section", "crash-symbols", "--goal", "testflight", "--write"])
        let (noneCode, none) = try await fixture.run(configureCommand(question) + ["--answer", "crash_symbols=none"])
        #expect(noneCode == 0)
        #expect(try fixture.object()["crashSymbols"] == .null)
        let (_, completionQuestion) = try await fixture.run(configureCommand(none))
        let (_, completionPreview) = try await fixture.run(configureCommand(completionQuestion)
            + ["--answer", "github_release=disabled", "--answer", "permission=report_only", "--answer", "crash_symbols=none",
               "--answer", "tag_scheme=release_candidate"])
        #expect(try fixture.object()["completion"] == nil)
        let (saved, _) = try await fixture.run(configureCommand(completionPreview))
        #expect(saved == 0)
        #expect(try fixture.object()["completion"] != nil)
        #expect(try fixture.object()["crashSymbols"] == .null)
        let before = try Data(contentsOf: URL(fileURLWithPath: fixture.path))
        let (again, _) = try await fixture.run(fixture.base + ["--section", "crash-symbols", "--goal", "testflight", "--write"])
        #expect(again == 0)
        #expect(try Data(contentsOf: URL(fileURLWithPath: fixture.path)) == before)
        let project = try ReleaseProjectRegistry.load(id: "application", from: fixture.registry)
        guard case .object(let canonical) = try ReleaseProjectRegistry.json(project) else { Issue.record("missing canonical JSON"); return }
        #expect(canonical["crashSymbols"] == .null)
    }

    @Test("identity or ASC mismatch cannot lift a release hold", arguments: [true, false])
    func mismatchedIdentity(local: Bool) async throws {
        let fixture = try ConfigureFixture(); defer { fixture.cleanup() }
        try await fixture.create()
        let before = try Data(contentsOf: URL(fileURLWithPath: fixture.path))
        let (code, _) = try await fixture.run(fixture.base + ["--section", "release", "--release-enabled", "true", "--online", "--write"],
            team: local ? "ZZZZZZZZZZ" : "ABCDEFGHIJ", bundle: local ? "com.example.application" : "com.example.other")
        #expect(code != 0)
        #expect(try Data(contentsOf: URL(fileURLWithPath: fixture.path)) == before)
    }

    @Test("a descriptor bound to an SSH alias host names its file and the rebinding")
    func aliasBoundDescriptor() async throws {
        let fixture = try ConfigureFixture(); defer { fixture.cleanup() }
        try await fixture.create()
        let file = URL(fileURLWithPath: fixture.path)
        try String(contentsOf: file, encoding: .utf8).replacingOccurrences(of: "\"github.com\"", with: "\"github.com-work\"")
            .write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        let (code, envelope) = try await fixture.run(fixture.base + ["--scheme", "Shipping"])
        #expect(code != 0)
        let message = envelope.error?.message ?? ""
        #expect(message.contains("alias host github.com-work") && message.contains(fixture.path) && message.contains("`repository.host`"))
    }

    @Test("create refuses a racing existing file and does not replace its bytes")
    func noOverwriteCreate() async throws {
        let fixture = try ConfigureFixture(); defer { fixture.cleanup() }
        let sentinel = Data("owner's newer record".utf8)
        let result = try await ProjectSetupStore.$beforeCommit.withValue({
            try sentinel.write(to: URL(fileURLWithPath: fixture.path))
        }) { try await fixture.run(fixture.base + ["--online", "--write"]) }
        #expect(result.0 != 0)
        #expect(try Data(contentsOf: URL(fileURLWithPath: fixture.path)) == sentinel)
    }

    @Test("old setup command names are absent")
    func noLegacyAliases() {
        let commands = ProjectsCommand.configuration.subcommands.map { $0.configuration.commandName }
        #expect(commands.contains("configure"))
        #expect(!commands.contains("setup-crash-symbols") && !commands.contains("setup-completion"))
    }
}
