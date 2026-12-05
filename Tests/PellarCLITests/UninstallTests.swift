import CryptoKit
import Darwin
import Foundation
import PellarASC
import PellarCore
@testable import PellarCLI
import Testing

@Suite("Complete uninstall")
struct UninstallTests {
    static let sha = String(repeating: "a1", count: 32)
    static let uuid = "0f3b6a52-8c1e-4d7a-9e21-5b7c2d4e6f80"
    static let records = "Library/Application Support/Pellar/ReleaseRecords"
    static let baseline = SHA256.hash(data: Data("[]".utf8)).map { String(format: "%02x", $0) }.joined()
    static let specification = #"{"openapi":"3.0.0","info":{"version":"1"},"paths":{}}"#
    static let specificationHash = SHA256.hash(data: Data(specification.utf8)).map { String(format: "%02x", $0) }.joined()
    static let pinned: String = {
        guard case .string(let hash)? = try? OfficialAPICatalog.bundled().metadata["specSHA256"] else { preconditionFailure("Missing bundled lock") }
        return hash
    }()
    static let recognized: [String: String] = [
        ".config/pellar/config.json": #"{"schemaVersion":"pellar/1.0.0"}"#,
        ".config/pellar/config.json.lock": "",
        ".config/pellar/.config.json.\(uuid)": #"{"schemaVersion":"pellar/1.0.0","profiles":{}}"#,
        ".config/pellar/setup-locks/\(sha)": "",
        "Library/Caches/Pellar/OfficialAPI/.\(pinned).compatible-cache.\(uuid)": specificationHash + "\n" + specification,
        "\(records)/runs/.publication.lock": "",
        "\(records)/artifacts/asset-library/preparations/baseline/\(baseline).json": "[]",
    ]

    private func populate(_ home: URL, _ names: [String]) throws {
        for name in names {
            let path = home.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            #expect(FileManager.default.createFile(atPath: path.path, contents: Data((Self.recognized[name] ?? "fixture").utf8),
                                                   attributes: [.posixPermissions: 0o600]))
        }
    }

    /// The purge names the outermost entry it does not recognize.
    private func names(_ result: Envelope, _ home: URL, _ extra: String) -> Bool {
        guard case .object(let details)? = result.error?.details ?? result.data, case .array(let listed)? = details["unrecognized"],
              let real = realpath(home.path, nil) else { return false }
        defer { free(real) }
        let full = String(cString: real) + "/" + extra
        return listed.contains { if case .string(let path) = $0 { full == path || full.hasPrefix(path + "/") } else { false } }
    }

    private func temporaryHome() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("pellar-uninstall-\(UUID())")
    }

    @Test("purge removes every recognized shape and nothing outside Pellar's folders")
    func purgesOnlyManagedData() async throws {
        let home = temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let derived = "Library/Developer/Xcode/DerivedData/Pellar-\(Self.sha)"
        let shared = [".appstoreconnect/private_keys/AuthKey_SHARED0001.p8", "external/manifest.json", derived + "/info.plist",
                      "Library/Developer/Xcode/DerivedData/ExampleApp-abc/info.plist"]
        try populate(home, Array(Self.recognized.keys) + shared)
        let outside = home.appendingPathComponent("external")
        let resolvedHome = try #require(realpath(home.path, nil))
        defer { free(resolvedHome) }
        let realHome = String(cString: resolvedHome)
        for (arguments, purged) in [([], false), (["--purge"], true), (["--purge"], true)] {
            let (code, envelope) = await uninstall(home: home, arguments, environment: ["PELLAR_RECORDS_DIRECTORY": outside.path],
                                                   expectLogins: purged)
            guard case .object(let data)? = envelope.data else { Issue.record("Missing uninstall result: \(envelope)"); return }
            #expect(code == 0 && data["purged"] == .bool(purged))
            #expect(data["externalOverrides"] == .object(["PELLAR_RECORDS_DIRECTORY": .string(outside.path)]))
            #expect(data["unrecognized"] == .array([]) && data["openRuns"] == .array([]))
            #expect(data["xcodeDerivedData"] == .array([.string(realHome + "/" + derived)]))
            for name in Self.recognized.keys {
                #expect(FileManager.default.fileExists(atPath: home.appendingPathComponent(name).path) == !purged, "\(name)")
            }
            for name in shared { #expect(try Data(contentsOf: home.appendingPathComponent(name)) == Data("fixture".utf8)) }
        }
        for folder in [".config/pellar", "Library/Application Support/Pellar", "Library/Caches/Pellar"] {
            #expect(!FileManager.default.fileExists(atPath: home.appendingPathComponent(folder).path))
        }
    }

    @Test("unknown files block cleanup even at paths reserved for Pellar data", arguments: [
        ".config/pellar/beta-descriptions.journal.json", ".config/pellar/notes/readme.txt",
        ".config/pellar/setup-locks/extra", ".config/pellar/.pellar-access/\(sha)/extra.txt",
        "Library/Caches/Pellar/extra", "Library/Caches/Pellar/OfficialAPI/extra.json",
        "Library/Caches/Pellar/OfficialAPI/\(sha).json", "Library/Caches/Pellar/Cache.db",
        "Library/Caches/Pellar/fsCachedData/extra",
        "Library/Application Support/Pellar/extra", "\(records)/extra", "\(records)/runs/extra",
        "\(records)/artifacts/custom/runs/\(uuid)/record.json", "\(records)/artifacts/asset-library/extra/file",
        "\(records)/artifacts/reports/extra", "\(records)/artifacts/api/preparations/custom-attempt.jsonl",
        "\(records)/artifacts/asset-library/preparations/baseline/notes.txt",
        "\(records)/artifacts/asset-library/preparations/asset/\(sha).json",
        "\(records)/outputs/extra.txt", "\(records)/outputs/sample-app/extra",
        "\(records)/backups/\(uuid)/manifest.json",
        ".config/pellar/projects/application.json", ".config/pellar/projects/.application.json.\(uuid)",
        ".config/pellar/projects/readme.txt", ".config/pellar/projects/drafts/a.json",
    ])
    func refusesUnrecognized(extra: String) async throws {
        let home = temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        try populate(home, Array(Self.recognized.keys) + [extra])
        let (code, result) = await uninstall(home: home, ["--purge"])
        #expect(code != 0 && names(result, home, extra))
        for name in Array(Self.recognized.keys) + [extra] {
            #expect(FileManager.default.fileExists(atPath: home.appendingPathComponent(name).path), "\(name)")
        }
    }

    @Test("a symlink inside Pellar's folders blocks the purge and its target survives")
    func refusesLinks() async throws {
        let home = temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        try populate(home, Array(Self.recognized.keys) + ["external/manifest.json"])
        let link = home.appendingPathComponent(".config/pellar/external")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: home.appendingPathComponent("external"))
        let (code, _) = await uninstall(home: home, ["--purge"])
        #expect(code != 0 && (try? FileManager.default.destinationOfSymbolicLink(atPath: link.path)) != nil)
        #expect(FileManager.default.fileExists(atPath: home.appendingPathComponent("external/manifest.json").path))
    }

    @Test("project configuration with unrecognized fields is preserved as a whole",
          arguments: ["top", "xcode", "configurationFile", "tagTemplate", "followUp", "completion", "testFlight"])
    func preservesExtendedProject(at location: String) async throws {
        let home = temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let projectPath = ".config/pellar/projects/sample-app.json"
        try populate(home, [projectPath, ".config/pellar/config.json"])
        let examples = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Examples/projects/sample-app.json")
        guard case .object(var project) = try CanonicalJSON.value(from: Data(contentsOf: examples)),
              case .object(var xcode)? = project["xcode"] else { Issue.record("invalid sample project"); return }
        let extra: JSONValue = .object(["teamChecklist": "user-maintained"])
        switch location {
        case "top": project["teamChecklist"] = "user-maintained"
        case "xcode": xcode["teamChecklist"] = "user-maintained"; project["xcode"] = .object(xcode)
        case "configurationFile":
            xcode["buildOverrides"] = .object(["configurationFile": .object(["path": "App.xcconfig", "sha256": .string(Self.sha),
                "teamChecklist": "user-maintained"])])
            project["xcode"] = .object(xcode)
        case "tagTemplate": project["tags"] = .object(["released": .object(["name": "v{marketingVersion}", "message": ["{tagName}"],
            "teamChecklist": "user-maintained"])])
        case "testFlight": project["testFlight"] = .object(["defaultGroups": ["test-group"], "teamChecklist": "user-maintained"])
        case "completion": project["completion"] = .object(["githubRelease": "disabled", "teamChecklist": "user-maintained"])
        default: project["followUp"] = extra
        }
        let url = home.appendingPathComponent(projectPath)
        let data = try CanonicalJSON.data(for: JSONValue.object(project))
        try data.write(to: url)
        #expect(throws: OpsError.self) { try ReleaseProjectRegistry.readDescriptor(id: "sample-app", at: url.path) }
        let (code, result) = await uninstall(home: home, ["--purge"])
        #expect(code != 0 && names(result, home, projectPath))
        #expect(try Data(contentsOf: url) == data)
        #expect(FileManager.default.fileExists(atPath: home.appendingPathComponent(".config/pellar/config.json").path))
    }

    @Test("a key inside Pellar data blocks the purge and is never deleted, whatever its name or place", arguments: [
        (".config/pellar/keys/AuthKey_TESTKEY001.p8", "fixture", ""),
        ("\(records)/outputs/sample-app/\(uuid)/AuthKey_TESTKEY002.p8", "fixture", ""),
        (".config/pellar/config.json", "-----BEGIN PRIVATE KEY-----\nfixture\n", "ASC_PRIVATE_KEY_PATH"),
        (".config/pellar/config.json.lock", "\n\n  -----BEGIN EC PRIVATE KEY-----\nfixture\n", ""),
        (".config/pellar/config.json.lock", "", "ASC_PRIVATE_KEY_PATH"),
        (".config/pellar/setup-locks/\(sha)", "", "ASC_CONFIG_PATH"),
        ("Library/Caches/Pellar/OfficialAPI/\(specificationHash).json", specification, "ASC_PRIVATE_KEY_PATH"),
        (".config/pellar/projects/.application.json.\(uuid)", "-----BEGIN PRIVATE KEY-----\nfixture\n", ""),
    ])
    func keepsKeyFiles(name: String, contents: String, reference: String) async throws {
        let home = temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        try populate(home, Array(Self.recognized.keys))
        let key = home.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: key.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(contents.utf8).write(to: key)
        var environment: [String: String] = [:]
        if reference == "ASC_PRIVATE_KEY_PATH" {
            environment[reference] = "~/" + name
            let selected = home.appendingPathComponent("selected.json")
            try Data(Self.recognized[".config/pellar/config.json"]!.utf8).write(to: selected)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: selected.path)
            environment["PELLAR_CONFIG"] = selected.path
        }
        if reference == "ASC_CONFIG_PATH" {
            let config = home.appendingPathComponent("asc-config.json")
            try JSONSerialization.data(withJSONObject: ["schemaVersion": "1.0.0", "privateKeyPath": key.path,
                "identity": ["kind": "team", "issuerID": "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee", "keyID": "CONFIGKEY1"]]).write(to: config)
            environment[reference] = config.path
        }
        let (_, preview) = await uninstall(home: home, [], environment: environment)
        #expect(names(preview, home, name))
        let (code, result) = await uninstall(home: home, ["--purge"], environment: environment)
        #expect(code != 0 && names(result, home, name))
        #expect(try Data(contentsOf: key) == Data(contents.utf8))
    }

    @Test("an unfinished or unreadable record blocks the purge", arguments: [
        "\(records)/runs/\(uuid)/record.lock", "\(records)/artifacts/product-pages/\(sha)/plan.json",
    ])
    func keepsOpenRuns(record: String) async throws {
        let home = temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        try populate(home, Array(Self.recognized.keys) + [record])
        let unit = home.appendingPathComponent(record).deletingLastPathComponent()
        let (preview, listed) = await uninstall(home: home, [])
        guard case .object(let data)? = listed.data, case .array(let runs)? = data["openRuns"] else { Issue.record("Missing open runs"); return }
        #expect(preview == 0 && runs.count == 1 && data["unrecognized"] == .array([]))
        let (refused, _) = await uninstall(home: home, ["--purge"])
        #expect(refused != 0 && FileManager.default.fileExists(atPath: unit.path))
        #expect(try Data(contentsOf: home.appendingPathComponent(record)) == Data("fixture".utf8))
    }

    @Test("a user-owned OpenAPI document named for its own checksum is retained")
    func foreignSpecification() async throws {
        let home = temporaryHome(); defer { try? FileManager.default.removeItem(at: home) }
        let file = "Library/Caches/Pellar/OfficialAPI/" + Self.specificationHash + ".json"
        try populate(home, Array(Self.recognized.keys) + [file])
        try Data(Self.specification.utf8).write(to: home.appendingPathComponent(file))
        let (code, result) = await uninstall(home: home, ["--purge"])
        #expect(code != 0 && names(result, home, file))
        #expect(try String(contentsOf: home.appendingPathComponent(file), encoding: .utf8) == Self.specification)
    }

    @Test("HTTP success preserves evidence until a verified business readback is journaled",
          .enabled(if: ProcessInfo.processInfo.environment["PELLAR_OPENAPI_SPEC_PATH"] != nil))
    func unfinishedBusinessReadback() async throws {
        let home = temporaryHome(); defer { try? FileManager.default.removeItem(at: home) }
        try populate(home, [".config/pellar/config.json"])
        let builder = try OfficialAPICatalog.bundled().requestBuilder()
        let input = APIOperationInput(operationID: "analyticsReportRequests_createInstance", body: ["data": [
            "type": "analyticsReportRequests", "attributes": ["accessType": "ONGOING"],
            "relationships": ["app": ["data": ["type": "apps", "id": "test-app"]]]]])
        let now = Date(), formatter = ISO8601DateFormatter()
        let plan = try APIMutationPlan.create(input: input, account: .individual(keyID: "SYNTHKEY01"), at: now, builder: builder)
        let records = ReleaseRecordArchive.resolvedLocation(home.appendingPathComponent(Self.records).path)
        let location = try ReleaseRecordArchive.$root.withValue(records) {
            try ManagedArtifacts.publishPlan(plan, lane: .api, planHash: plan.planHash)
        }
        let store = APIMutationJournalStore(url: URL(fileURLWithPath: location.journalPath), builder: builder)
        let started = try store.start(plan: plan, at: now)
        let grant = APIMutationAuthorization(planHash: plan.planHash, runID: started.runID, authorizationID: Self.uuid,
            confirmationText: "Perform the selected test operation", authorizedAt: formatter.string(from: now.addingTimeInterval(-1)),
            expiresAt: formatter.string(from: now.addingTimeInterval(600)))
        let intent = try store.claim(plan: plan, authorization: grant, at: now)
        let http = try store.succeed(plan: plan, expectedHead: intent.head, at: now, httpStatus: 201, responseSHA256: Self.sha, responseBytes: 0)
        _ = try store.recordObservation(plan: plan, journal: http, facts: ["state": "unknown"], at: now)
        let (refused, result) = await uninstall(home: home, ["--purge"])
        #expect(refused != 0)
        guard case .object(let details)? = result.error?.details, case .array(let runs)? = details["openRuns"],
              case .object(let first)? = runs.first else {
            Issue.record("Expected an unfinished business readback"); return
        }
        #expect(first["status"] == "awaiting_business_readback")
        #expect(try store.load(plan: plan).head == http.head)
        _ = try store.recordObservation(plan: plan, journal: http, facts: ["state": "matched", "resourceID": "test-request"], at: now)
        #expect(try store.load(plan: plan).businessReadbackVerified)
        let (purged, _) = await uninstall(home: home, ["--purge"], expectLogins: true)
        #expect(purged == 0 && !FileManager.default.fileExists(atPath: location.planPath))
    }

    @Test("a staged file whose contents differ from its receipt is restored intact")
    func restoresUnverifiedCapture() throws {
        let home = temporaryHome(); defer { try? FileManager.default.removeItem(at: home) }
        let name = ".config/pellar/config.json"
        try populate(home, [name])
        let store = try UninstallStorage(home: home.path)
        var inventory = store.inventory(of: try store.existingPaths(), environment: ["HOME": home.path])
        try #require(inventory.files.count == 1)
        inventory.files[0].verifiedDigest = SHA256.hash(data: Data("different contents".utf8))
        #expect(throws: OpsError.self) { try store.remove(inventory) }
        #expect(try String(contentsOf: home.appendingPathComponent(name), encoding: .utf8) == Self.recognized[name])
        #expect(try FileManager.default.contentsOfDirectory(atPath: home.appendingPathComponent(".config/pellar").path) == ["config.json"])
    }

    @Test("an active file lock stops the entire purge")
    func refusesActiveLock() async throws {
        let home = temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        try populate(home, Array(Self.recognized.keys))
        let lock = home.appendingPathComponent(".config/pellar/config.json.lock").path
        let descriptor = open(lock, O_RDWR)
        defer { close(descriptor) }
        try #require(descriptor >= 0 && flock(descriptor, LOCK_EX | LOCK_NB) == 0)
        let (code, _) = await uninstall(home: home, ["--purge"])
        #expect(code != 0)
        for name in Self.recognized.keys {
            #expect(FileManager.default.fileExists(atPath: home.appendingPathComponent(name).path), "\(name)")
        }
    }

    @Test("a file changed after inspection stops cleanup before any verified file is removed")
    func refusesChangedFile() throws {
        let home = temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        try populate(home, Array(Self.recognized.keys))
        let store = try UninstallStorage(home: home.path)
        let inventory = store.inventory(of: try store.existingPaths(), environment: ["HOME": home.path])
        #expect(inventory.files.count == Self.recognized.count && inventory.unrecognized.isEmpty)
        let path = home.appendingPathComponent(".config/pellar/config.json")
        try Data("replacement".utf8).write(to: path, options: .atomic)
        #expect(throws: OpsError.self) { try store.remove(inventory) }
        #expect(try Data(contentsOf: path) == Data("replacement".utf8))
        for name in Self.recognized.keys {
            #expect(FileManager.default.fileExists(atPath: home.appendingPathComponent(name).path), "\(name)")
        }
    }

    @Test("a real unfinished beta journal inside preparations survives together with all verified files")
    func keepsCustomBetaJournal() async throws {
        let home = temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        try populate(home, Array(Self.recognized.keys))
        let folder = home.appendingPathComponent(Self.records + "/artifacts/api/preparations")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let draft = home.appendingPathComponent("draft.json")
        let plan = folder.appendingPathComponent("custom-plan.json")
        let journal = folder.appendingPathComponent("custom-journal.jsonl")
        try AssetLibraryFiles.write(JSONValue.object(["schemaVersion": "pellar/1.0.0", "createdAt": "2026-12-02T00:00:00Z",
            "appID": "app-1", "bundleID": "com.example.app", "action": "create",
            "attributes": .object(["locale": "en-US", "description": "Synthetic fixture"])]), to: draft)
        for args in [
            ["beta-descriptions", "plan", "create", "--input", draft.path, "--output", plan.path],
            ["beta-descriptions", "run", "start", "--plan", plan.path, "--journal", journal.path],
        ] {
            let lines = OutputLines()
            let code = await ASCOverrides.$environment.withValue(["HOME": home.path]) {
                await CLIRunner.run(root: PellarCommand.self, toolName: "pellar", arguments: args + ["--json"],
                    channels: .init(out: lines.append, err: { _ in }))
            }
            try #require(code == 0, Comment(rawValue: lines.lines.joined()))
        }
        let before = try Data(contentsOf: journal)
        let (code, result) = await uninstall(home: home, ["--purge"])
        #expect(code != 0 && names(result, home, Self.records + "/artifacts/api/preparations/custom-journal.jsonl"))
        #expect(try Data(contentsOf: journal) == before)
        #expect(FileManager.default.fileExists(atPath: home.appendingPathComponent(".config/pellar/config.json").path))
    }

    @Test("an interrupted release remains resumable and uninstall preserves its live and durable journals")
    func keepsInterruptedRelease() async throws {
        let home = temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        try populate(home, [".config/pellar/config.json"])
        let root = ReleaseRecordArchive.resolvedLocation(home.appendingPathComponent(Self.records).path)
        let output = root + "/outputs/app/" + Self.uuid
        try ReleaseRecordArchive.directory(output)
        let plan = try ReviewLoginSetupTests.plan(demoAccount: false)
        let planPath = output + "/" + ReleaseRecordArchive.planFileName
        try SecureLocalFile.writePrivate(CanonicalJSON.data(for: plan), to: planPath)
        let journal = ReleaseJournalStore(url: URL(fileURLWithPath: output + "/" + ReleaseRecordArchive.journalFileName))
        let step = try #require(plan.steps.first?.id)
        try ReleaseRecordArchive.$root.withValue(root) {
            _ = try journal.start(plan: plan, runID: Self.uuid, at: Date())
            _ = try journal.append(.init(kind: .runCancelled, stepID: step), boundTo: plan, at: Date())
        }
        let (code, result) = await uninstall(home: home, ["--purge"])
        #expect(code != 0)
        guard case .object(let details)? = result.error?.details else { Issue.record("Missing uninstall error details"); return }
        guard case .array(let runs)? = details["openRuns"] else { Issue.record("Missing unfinished runs"); return }
        #expect(runs.count == 3 && details["unrecognized"] == .array([]))
        for case .object(let row) in runs {
            #expect(row["status"] == "interrupted")
            guard case .object(let action)? = row["nextAction"], case .array(let command)? = action["command"] else { Issue.record("Missing status command"); return }
            #expect(command.prefix(3) == ["pellar", "run", "status"] && command.contains(.string(journal.url.path)))
        }
        let cancel = await localCommand(["run", "cancel-prepared", "--plan", planPath, "--journal", journal.url.path, "--run-id", Self.uuid], home: home)
        #expect(cancel.0 != 0)
        #expect(try journal.load(boundTo: plan).events.last?.kind == .runCancelled)
        #expect(FileManager.default.fileExists(atPath: root + "/runs/" + Self.uuid + "/" + ReleaseRecordArchive.journalFileName))
    }

    private func localCommand(_ args: [String], home: URL) async -> (Int32, [String: JSONValue]) {
        let out = OutputLines()
        let code = await ASCOverrides.$environment.withValue(["HOME": home.path]) {
            await CLIRunner.run(root: PellarCommand.self, toolName: "pellar", arguments: args + ["--json", "--non-interactive"],
                channels: .init(out: out.append, err: { _ in }))
        }
        let envelope = try? JSONDecoder().decode(Envelope.self, from: Data(out.lines.joined().utf8))
        if case .object(let object)? = envelope?.data { return (code, object) }
        return (code, [:])
    }

    @Test("an untouched preparation blocks purge until its exact local cancellation is durable", arguments: [false, true])
    func cancelPreparedThroughUninstall(loseOriginal: Bool) async throws {
        let home = temporaryHome(); defer { try? FileManager.default.removeItem(at: home) }
        try populate(home, [".config/pellar/config.json"])
        let root = ReleaseRecordArchive.resolvedLocation(home.appendingPathComponent(Self.records).path)
        let output = root + "/outputs/sample/" + Self.uuid
        try ReleaseRecordArchive.directory(output)
        let plan = try ReviewLoginSetupTests.plan(demoAccount: false)
        let planPath = output + "/" + ReleaseRecordArchive.planFileName
        let journalPath = output + "/" + ReleaseRecordArchive.journalFileName
        try ReleasePlanFile.write(plan, to: URL(fileURLWithPath: planPath))
        var args = ["--plan", planPath, "--journal", journalPath]
        try #require(await localCommand(["run", "start"] + args + ["--run-id", Self.uuid], home: home).0 == 0)
        var liveJournal = journalPath
        if loseOriginal {
            try FileManager.default.removeItem(atPath: journalPath)
            let (code, stopped) = await uninstall(home: home, ["--purge"])
            guard case .object(let details)? = stopped.error?.details, case .array(let rows)? = details["openRuns"] else {
                Issue.record("Missing restore guidance"); return
            }
            #expect(code == 78 && details["unrecognized"] == .array([]))
            for case .object(let row) in rows {
                #expect(row["status"] == "original_missing")
                #expect(row["nextAction"] == ManagedArtifacts.next(["pellar", "release-records", "restore", "--run-id", Self.uuid]))
            }
            let restored = await localCommand(["release-records", "restore", "--run-id", Self.uuid], home: home)
            guard case .object(let artifacts)? = restored.1["artifacts"], case .string(let path)? = artifacts["journalPath"] else { Issue.record("Restore failed"); return }
            liveJournal = path
            args = ["--plan", planPath, "--journal", liveJournal]
        }
        let (blocked, preview) = await uninstall(home: home, ["--purge"])
        guard case .object(let details)? = preview.error?.details, case .array(let runs)? = details["openRuns"],
              let row = runs.first(where: { if case .object(let row) = $0 { row["path"] == .string(output) } else { false } }),
              case .object(let fields) = row, case .object(let next)? = fields["nextAction"], let argv = next["command"] else {
            Issue.record("Missing cancellation continuation"); return
        }
        let command = try JSONDecoder().decode([String].self, from: CanonicalJSON.data(for: argv))
        #expect(blocked == 78 && command == ["pellar", "run", "cancel-prepared"] + args + ["--run-id", Self.uuid])
        #expect(await localCommand(["run", "cancel-prepared"] + args + ["--run-id", UUID().uuidString.lowercased()], home: home).0 == 78)
        for _ in 0..<2 { try #require(await localCommand(Array(command.dropFirst()), home: home).0 == 0) }
        let store = ReleaseJournalStore(url: URL(fileURLWithPath: liveJournal))
        let journal = try store.load(boundTo: plan)
        #expect(journal.events.map(\.kind) == [.runStarted, .preparationCancelled])
        #expect(ReleaseMachineProjection.state(for: plan, journal: journal).nextAction == .none)
        #expect(throws: ReleaseJournalError.self) { try store.append(.init(kind: .stepObserved, stepID: plan.steps[0].id), boundTo: plan, at: Date()) }
        let status = await localCommand(["run", "status"] + args, home: home)
        if case .object(let state)? = status.1["state"] { #expect(state["status"] == "cancelled" && state["nextAction"] == "none") }
        else { Issue.record("Missing run status") }
        #expect(await uninstall(home: home, ["--purge"], expectLogins: true).0 == 0)
        #expect(!FileManager.default.fileExists(atPath: root))
    }

    @Test("completed release cleanup verifies its records and keeps Xcode export products")
    func completedReleaseArtifacts() async throws {
        let home = temporaryHome(); defer { try? FileManager.default.removeItem(at: home) }
        try populate(home, [".config/pellar/config.json"])
        let root = ReleaseRecordArchive.resolvedLocation(home.appendingPathComponent(Self.records).path)
        let output = root + "/outputs/sample/" + Self.uuid
        let archive = output + "/Sample.xcarchive", ipa = output + "/export/Sample.ipa"
        let environment = ProcessInfo.processInfo.environment
        let exportFixture = environment["PELLAR_REHEARSAL_EXPORT_FIXTURE"].map { URL(fileURLWithPath: $0) }
        let packagedCheck = environment["PELLAR_REHEARSAL_EXPORT_CHECK"]
        try #require((exportFixture == nil) == (packagedCheck == nil))
        let ipaBytes: Data
        if let exportFixture {
            let ipas = try FileManager.default.contentsOfDirectory(at: exportFixture, includingPropertiesForKeys: nil)
                .filter { $0.pathExtension == "ipa" }
            try #require(ipas.count == 1)
            ipaBytes = try Data(contentsOf: ipas[0])
        } else {
            ipaBytes = Data("fixture ipa".utf8)
        }
        let archiveBytes = Data("fixture archive".utf8), options = Data("fixture options".utf8)
        try SecureLocalFile.writePrivate(archiveBytes, to: archive + "/Info.plist")
        try SecureLocalFile.writePrivate(ipaBytes, to: ipa)
        let exportOptions = try PropertyListSerialization.data(fromPropertyList: ["method": "app-store-connect"], format: .xml, options: 0)
        let distributionSummary = try PropertyListSerialization.data(fromPropertyList: ["Sample": []], format: .xml, options: 0)
        let exportCompanions = try Dictionary(uniqueKeysWithValues: [
            ("DistributionSummary.plist", distributionSummary), ("ExportOptions.plist", exportOptions),
            ("Packaging.log", Data("Exported Sample.ipa\n".utf8)),
        ].map { name, fixtureBytes in
            let bytes = try exportFixture.map { try Data(contentsOf: $0.appendingPathComponent(name)) } ?? fixtureBytes
            return (output + "/export/" + name, bytes)
        })
        for (path, bytes) in exportCompanions { try SecureLocalFile.writePrivate(bytes, to: path) }
        let retained = ([archive, ipa] + exportCompanions.keys).sorted().map(JSONValue.string)
        let archiveHash = try ArtifactHashing.sha256Tree(of: URL(fileURLWithPath: archive))
        let ipaHash = try ArtifactHashing.sha256(of: URL(fileURLWithPath: ipa))
        let source = try ReviewLoginSetupTests.plan(demoAccount: false)
        let optionsPath = output + "/ExportOptions.plist", draftPath = output + "/release-draft.json"
        try SecureLocalFile.writePrivate(options, to: optionsPath)
        let draft = ReleasePlanDraft(createdAt: source.createdAt, app: source.app, release: source.release, build: source.build,
            archive: .init(path: archive), export: .init(optionsPath: optionsPath, generatedOptionsSHA256: try ArtifactHashing.sha256(of: URL(fileURLWithPath: optionsPath))),
            source: source.source, artifact: .init(path: ipa, sourceCommit: source.source.commit, bundleIdentifier: source.app.bundleIdentifier,
                marketingVersion: source.release.marketingVersion, build: source.release.build),
            testFlight: .init(groups: [.init(id: "internal", audience: .internal, distribution: .automatic)], betaReviewIntent: .none))
        try SecureLocalFile.writePrivate(CanonicalJSON.data(for: draft), to: draftPath)
        let plan = try ReleasePlanFactory.create(from: draft)
        try ReleasePlanFile.write(plan, to: URL(fileURLWithPath: output + "/" + ReleaseRecordArchive.planFileName))
        let store = ReleaseJournalStore(url: URL(fileURLWithPath: output + "/" + ReleaseRecordArchive.journalFileName))
        let log = output + "/command-logs/" + Self.uuid + "-xcodebuild.stderr.log"
        try SecureLocalFile.writePrivate(Data("log".utf8), to: log)
        let sidecar = archive + ".pellar-provenance.json"
        let provenance: JSONValue = ["schemaVersion": .string(PellarSchemaVersion.v1), "sourceCommit": .string(plan.source.commit),
            "planHash": .string(plan.planHash), "archiveSHA256": .string(archiveHash), "attemptID": .string(Self.uuid)]
        let provenanceEncoder = JSONEncoder()
        provenanceEncoder.outputFormatting = [.sortedKeys]
        try SecureLocalFile.writePrivate(provenanceEncoder.encode(provenance), to: sidecar)
        let exportAttempt = UUID().uuidString.lowercased()
        let reservation = output + "/export/XcodeExportBuildUploadReservation-" + plan.planHash + ".json"
        let exportRecord: JSONValue = ["schemaVersion": "pellar/3.0.0", "state": "completed", "planHash": .string(plan.planHash),
            "marketingVersion": .string(plan.release.marketingVersion), "build": .string(plan.release.build),
            "exportAttemptID": .string(exportAttempt), "artifactSHA256": .string(ipaHash)]
        try SecureLocalFile.writePrivate(CanonicalJSON.data(for: exportRecord), to: reservation)
        try ReleaseRecordArchive.$root.withValue(root) {
            _ = try store.start(plan: plan, runID: Self.uuid, at: Date())
            for step in plan.steps {
                var facts = RunCommandTests.tagWorkflowEvidence(step, plan, artifactHash: ipaHash)
                if step.kind == .archive {
                    _ = try store.append(.init(kind: .applyStarted, stepID: step.id, attemptID: Self.uuid,
                        evidence: ["replaySafety": "idempotent_by_attempt_id", "_ops_signing_identity": .null]), boundTo: plan, at: Date())
                    _ = try store.append(.init(kind: .applyAccepted, stepID: step.id, attemptID: Self.uuid, evidence: [
                        "command_stderr_log_path": .string(log), "command_stderr_log_bytes": 3,
                        "command_stderr_log_sha256": .string(try ArtifactHashing.sha256(of: URL(fileURLWithPath: log)))]), boundTo: plan, at: Date())
                    facts["archive_sha256"] = .string(archiveHash)
                    facts["archive_path"] = .string(archive)
                }
                if step.kind == .export {
                    _ = try store.append(.init(kind: .applyStarted, stepID: step.id, attemptID: exportAttempt,
                        evidence: ["replaySafety": "idempotent_by_attempt_id", "_ops_signing_identity": .null]), boundTo: plan, at: Date())
                    facts["xcode_export_attempt_id"] = .string(exportAttempt)
                    facts["xcode_export_artifact_sha256"] = .string(ipaHash)
                }
                _ = try store.append(.init(kind: .stepSucceeded, stepID: step.id, evidence: facts), boundTo: plan, at: Date())
            }
            _ = try store.append(.init(kind: .runCompleted), boundTo: plan, at: Date())
        }
        if let packagedCheck {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            process.arguments = [packagedCheck, home.path, archive, ipa, store.url.path]
            try process.run()
            process.waitUntilExit()
            try #require(process.terminationStatus == 0)
            return
        }
        let (previewCode, preview) = await uninstall(home: home, [])
        guard case .object(let previewData)? = preview.data else { Issue.record("Missing uninstall preview"); return }
        #expect(previewCode == 0 && previewData["unrecognized"] == .array([]))
        #expect(previewData["retainedBuildArtifacts"] == .array(retained))
        let ipaURL = URL(fileURLWithPath: ipa)
        try Data("changed ipa".utf8).write(to: ipaURL)
        let (invalidIPACode, invalidIPA) = await uninstall(home: home, ["--purge"])
        guard case .object(let invalidIPADetails)? = invalidIPA.error?.details else { Issue.record("Missing purge error"); return }
        #expect(invalidIPACode == 78 && invalidIPADetails["unrecognized"] == .array(([ipa] + exportCompanions.keys).sorted().map(JSONValue.string)))
        try ipaBytes.write(to: ipaURL)
        for path in [draftPath, optionsPath, log, sidecar, reservation] {
            let url = URL(fileURLWithPath: path), bytes = try Data(contentsOf: url)
            try Data("changed".utf8).write(to: url)
            let (code, failure) = await uninstall(home: home, ["--purge"])
            guard case .object(let details)? = failure.error?.details else { Issue.record("Missing purge error"); return }
            #expect(code == 78 && details["unrecognized"] == .array([.string(path)]))
            try bytes.write(to: url)
        }
        let packagingPath = output + "/export/Packaging.log"
        let external = home.appendingPathComponent("owner.log")
        let ownerBytes = Data("mine".utf8)
        try SecureLocalFile.writePrivate(ownerBytes, to: external.path)
        try FileManager.default.removeItem(atPath: packagingPath)
        try FileManager.default.createSymbolicLink(atPath: packagingPath, withDestinationPath: external.path)
        #expect(await uninstall(home: home, ["--purge"]).0 == 78)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: packagingPath) == external.path)
        try FileManager.default.removeItem(atPath: packagingPath)
        try FileManager.default.linkItem(atPath: external.path, toPath: packagingPath)
        #expect(await uninstall(home: home, ["--purge"]).0 == 78)
        #expect(try Data(contentsOf: URL(fileURLWithPath: packagingPath)) == ownerBytes)
        try FileManager.default.removeItem(atPath: packagingPath)
        try SecureLocalFile.writePrivate(try #require(exportCompanions[packagingPath]), to: packagingPath)
        #expect(await uninstall(home: home, ["--purge"], environment: ["ASC_PRIVATE_KEY_PATH": packagingPath]).0 == 78)
        for extra in [output + "/export/notes.txt", output + "/Packaging.log"] {
            try SecureLocalFile.writePrivate(ownerBytes, to: extra)
            let (code, failure) = await uninstall(home: home, ["--purge"])
            guard case .object(let details)? = failure.error?.details else { Issue.record("Missing purge error"); return }
            #expect(code == 78 && details["unrecognized"] == .array([.string(extra)]))
            #expect(try Data(contentsOf: URL(fileURLWithPath: extra)) == ownerBytes)
            try FileManager.default.removeItem(atPath: extra)
        }
        let (code, envelope) = await uninstall(home: home, ["--purge"], expectLogins: true)
        guard case .object(let data)? = envelope.data else { Issue.record("Completed purge failed: \(envelope)"); return }
        #expect(code == 0 && data["retainedBuildArtifacts"] == .array(retained))
        #expect(try Data(contentsOf: URL(fileURLWithPath: ipa)) == ipaBytes)
        #expect(try Data(contentsOf: URL(fileURLWithPath: archive + "/Info.plist")) == archiveBytes)
        #expect(try Data(contentsOf: external) == ownerBytes)
        for (path, bytes) in exportCompanions { #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == bytes) }
        for path in [draftPath, optionsPath, sidecar, reservation, log, store.url.path, root + "/backups", root + "/runs"] {
            #expect(!FileManager.default.fileExists(atPath: path))
        }
    }

    @Test("a record directory left inside Pellar data after its setting is removed blocks the purge")
    func refusesFormerRecordDirectories() async throws {
        let home = temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let run = home.appendingPathComponent(".config/pellar/records/runs/\(Self.uuid)")
        try FileManager.default.createDirectory(at: run, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let (code, _) = await uninstall(home: home, ["--purge"])
        #expect(code != 0 && FileManager.default.fileExists(atPath: run.path))
    }

    @Test("a custom record directory does not hide unfinished runs in the default one")
    func checksDefaultRecordsBesideCustomOnes() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("pellar-uninstall-\(UUID())")
        defer { try? FileManager.default.removeItem(at: home) }
        let run = home.appendingPathComponent("\(Self.records)/runs/\(Self.uuid)")
        try FileManager.default.createDirectory(at: run, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let custom = home.appendingPathComponent("records")
        try FileManager.default.createDirectory(at: custom, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let environment = ["PELLAR_RECORDS_DIRECTORY": custom.path]
        let (_, listed) = await uninstall(home: home, [], environment: environment)
        guard case .object(let data)? = listed.data, case .array(let runs)? = data["openRuns"] else { Issue.record("Missing open runs"); return }
        #expect(runs.count == 1)
        let (refused, _) = await uninstall(home: home, ["--purge"], environment: environment)
        #expect(refused != 0 && FileManager.default.fileExists(atPath: run.path))
    }

    @Test("a symlinked ~/.config is followed; Pellar's own directory is not")
    func followsSymlinkedParent() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("pellar-uninstall-\(UUID())")
        defer { try? FileManager.default.removeItem(at: home) }
        let dotfiles = home.appendingPathComponent("dotfiles/config")
        try FileManager.default.createDirectory(at: dotfiles.appendingPathComponent("pellar"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: home.appendingPathComponent(".config"), withDestinationURL: dotfiles)
        let paths = try UninstallStorage(home: home.path).existingPaths()
        #expect(paths.count == 1 && paths.first?.hasSuffix("/.config/pellar") == true)
    }

    @Test("refuse a symlinked managed path before any cleanup")
    func refusesSymlinkedRoot() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("pellar-uninstall-\(UUID())")
        defer { try? FileManager.default.removeItem(at: home) }
        let config = home.appendingPathComponent(".config")
        try FileManager.default.createDirectory(at: config, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: config.appendingPathComponent("pellar"), withDestinationURL: home)
        #expect(throws: OpsError.self) { try UninstallStorage(home: home.path).existingPaths() }
    }

    private func uninstall(home: URL, _ arguments: [String], environment: [String: String] = [:],
                           expectLogins: Bool = false) async -> (Int32, Envelope) {
        let out = OutputLines()
        let code = await ASCOverrides.$environment.withValue(environment.merging(["HOME": home.path]) { $1 }) {
            await UninstallStorage.$removeReviewLogins.withValue({ #expect(expectLogins, "review logins removed before refusal") }) {
                await CLIRunner.run(root: PellarCommand.self, toolName: "pellar",
                    arguments: ["uninstall", "--json"] + arguments, channels: .init(out: out.append, err: { _ in }))
            }
        }
        let envelope = try! JSONDecoder().decode(Envelope.self, from: Data(out.lines.joined(separator: "\n").utf8))
        return (code, envelope)
    }
}
