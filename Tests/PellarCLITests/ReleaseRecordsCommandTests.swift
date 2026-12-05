import Foundation
import PellarASC
import PellarCore
@testable import PellarCLI
import Testing

@Suite("Durable release record CLI recovery")
struct ReleaseRecordsCommandTests {
    @Test("list and restore recover the exact run without credentials, grants or remote writes")
    func listAndRestore() async throws {
        let root = "/private/tmp/pellar-record-cli-" + UUID().uuidString.lowercased()
        defer { try? FileManager.default.removeItem(atPath: root) }
        try ReleaseRecordArchive.directory(root)
        let plan = try ReviewLoginSetupTests.plan(demoAccount: false)
        let store = ReleaseJournalStore(url: URL(fileURLWithPath: root + "/original.jsonl"))
        let runID = UUID().uuidString.lowercased()
        try ReleaseRecordArchive.$root.withValue(root + "/records") {
            _ = try store.start(plan: plan, runID: runID, at: Date())
        }
        let original = try Data(contentsOf: store.url)
        try FileManager.default.removeItem(at: store.url)
        let environment = ["HOME": root, "PELLAR_RECORDS_DIRECTORY": root + "/records"]
        let listed = await run(["release-records", "list", "--app", plan.app.id], environment: environment)
        #expect(listed.0 == 0 && listed.1?.ok == true)
        guard case .object(let data)? = listed.1?.data, case .array(let items)? = data["items"] else {
            Issue.record("Missing release records"); return
        }
        #expect(items.count == 1)
        let restored = await run(["release-records", "restore", "--run-id", runID], environment: environment)
        #expect(restored.0 == 0 && restored.1?.ok == true)
        guard case .object(let restoredData)? = restored.1?.data else { Issue.record("Missing restored identity"); return }
        #expect(restoredData["runID"] == .string(runID))
        #expect(restoredData["authorizationRestored"] == false && restoredData["remoteWrites"] == false)
        guard case .object(let artifacts)? = restoredData["artifacts"], case .string(let journalPath)? = artifacts["journalPath"],
              case .object(let next)? = restoredData["nextAction"], case .array(let command)? = next["command"] else { Issue.record("Missing exact recovery artifacts"); return }
        #expect(try Data(contentsOf: URL(fileURLWithPath: journalPath)) == original)
        #expect(command.contains("reconcile") && !command.contains("resume"))
        #expect(!FileManager.default.fileExists(atPath: URL(fileURLWithPath: journalPath).deletingLastPathComponent().appendingPathComponent("authorization.json").path))
        let duplicate = await run(["release-records", "restore", "--run-id", runID, "--output-directory", root + "/duplicate"], environment: environment)
        #expect(duplicate.0 != 0)
        #expect(!FileManager.default.fileExists(atPath: root + "/duplicate/release.release-journal.jsonl"))
    }

    @Test("a mistyped restore leaves listing intact and an incomplete run stays visible")
    func mistypedRestoreKeepsListing() async throws {
        let root = "/private/tmp/pellar-record-cli-" + UUID().uuidString.lowercased()
        defer { try? FileManager.default.removeItem(atPath: root) }
        try ReleaseRecordArchive.directory(root)
        let plan = try ReviewLoginSetupTests.plan(demoAccount: false)
        let store = ReleaseJournalStore(url: URL(fileURLWithPath: root + "/original.jsonl"))
        let runID = UUID().uuidString.lowercased()
        try ReleaseRecordArchive.$root.withValue(root + "/records") {
            _ = try store.start(plan: plan, runID: runID, at: Date())
        }
        let environment = ["HOME": root, "PELLAR_RECORDS_DIRECTORY": root + "//records/"]
        let typo = UUID().uuidString.lowercased()
        let restore = await run(["release-records", "restore", "--run-id", typo], environment: environment)
        #expect(restore.0 != 0)
        #expect(!FileManager.default.fileExists(atPath: root + "/records/runs/" + typo))
        let poisoned = UUID().uuidString.lowercased()
        try ReleaseRecordArchive.directory(root + "/records/runs/" + poisoned)
        try ReleaseRecordArchive.directory(root + "/records/backups/" + poisoned)
        _ = try SecureLocalFile.publishPrivate(Data(), at: root + "/records/runs/" + poisoned + "/record.lock", replacingExisting: false)
        let listed = await run(["release-records", "list"], environment: environment)
        #expect(listed.0 == 0 && listed.1?.ok == true)
        guard case .object(let data)? = listed.1?.data, case .array(let items)? = data["items"] else {
            Issue.record("Missing release records"); return
        }
        let rows: [[String: JSONValue]] = items.compactMap { item in
            if case .object(let row) = item { return row }
            return nil
        }
        #expect(rows.count == 2)
        let incomplete = rows.first { $0["runID"] == .string(poisoned) }
        #expect(incomplete?["status"] == .string("incomplete_record") && incomplete?["hasBackup"] == false)
        if case .object(let next)? = incomplete?["nextAction"] { #expect(next["kind"] == .string("blocked") && next["command"] == nil) }
        else { Issue.record("Incomplete record has no blocked next action") }
        #expect(rows.contains { row in
            guard case .object(let artifacts)? = row["artifacts"] else { return false }
            return artifacts["runID"] == .string(runID)
        })
    }

    @Test("a run that lost its index after a checkpoint is listed as blocked, not offered an impossible restore")
    func indexLossBlocksRestore() async throws {
        let root = "/private/tmp/pellar-record-cli-" + UUID().uuidString.lowercased()
        defer { try? FileManager.default.removeItem(atPath: root) }
        try ReleaseRecordArchive.directory(root)
        let plan = try ReviewLoginSetupTests.plan(demoAccount: false)
        let store = ReleaseJournalStore(url: URL(fileURLWithPath: root + "/original.jsonl"))
        let runID = UUID().uuidString.lowercased()
        try ReleaseRecordArchive.$root.withValue(root + "/records") {
            _ = try store.start(plan: plan, runID: runID, at: Date())
        }
        try FileManager.default.removeItem(atPath: root + "/records/runs/" + runID + "/record.json")
        try FileManager.default.removeItem(at: store.url)
        let environment = ["HOME": root, "PELLAR_RECORDS_DIRECTORY": root + "/records"]
        let listed = await run(["release-records", "list"], environment: environment)
        #expect(listed.0 == 0)
        guard case .object(let data)? = listed.1?.data, case .array(let items)? = data["items"], items.count == 1,
              case .object(let row) = items[0], case .object(let next)? = row["nextAction"] else {
            Issue.record("Missing incomplete record"); return
        }
        #expect(row["status"] == .string("incomplete_record") && row["hasBackup"] == true)
        #expect(next["kind"] == .string("blocked") && next["command"] == nil)
        let restore = await run(["release-records", "restore", "--run-id", runID], environment: environment)
        #expect(restore.0 != 0)
    }

    @Test("the default restore output refuses a symlinked outputs directory inside the record tree")
    func defaultOutputRefusesSymlink() async throws {
        let root = "/private/tmp/pellar-record-cli-" + UUID().uuidString.lowercased()
        defer { try? FileManager.default.removeItem(atPath: root) }
        try ReleaseRecordArchive.directory(root)
        try ReleaseRecordArchive.directory(root + "/elsewhere")
        let plan = try ReviewLoginSetupTests.plan(demoAccount: false)
        let store = ReleaseJournalStore(url: URL(fileURLWithPath: root + "/original.jsonl"))
        let runID = UUID().uuidString.lowercased()
        try ReleaseRecordArchive.$root.withValue(root + "/records") {
            _ = try store.start(plan: plan, runID: runID, at: Date())
        }
        try FileManager.default.removeItem(at: store.url)
        try FileManager.default.createSymbolicLink(atPath: root + "/records/outputs", withDestinationPath: root + "/elsewhere")
        let restore = await run(["release-records", "restore", "--run-id", runID], environment: ["HOME": root, "PELLAR_RECORDS_DIRECTORY": root + "/records"])
        #expect(restore.0 != 0)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root + "/elsewhere").isEmpty)
    }

    private func run(_ arguments: [String], environment: [String: String]) async -> (Int32, Envelope?) {
        let lines = OutputLines()
        let code = await ASCOverrides.$environment.withValue(environment) {
            await CLIRunner.run(root: PellarCommand.self, toolName: "pellar", arguments: arguments + ["--json", "--non-interactive"],
                channels: .init(out: { lines.append($0) }, err: { _ in }))
        }
        return (code, try? JSONDecoder().decode(Envelope.self, from: Data(lines.text.utf8)))
    }
}
