import Foundation
@testable import PellarCore
import Testing

@Suite("Durable release records and exact backup recovery")
struct ReleaseRecordArchiveTests {
    private func fixture() throws -> (URL, ReleasePlan) {
        let root = URL(fileURLWithPath: "/private/tmp/pellar-records-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let draft = try RemoteBuildPlanTests.draft()
        return (root, try ReleasePlanFactory.create(from: draft, predecessor: nil, remoteBuild: RemoteBuildPlanTests.reference(draft)))
    }

    @Test("first publication and listing require the same private lock before touching a run directory")
    func publicationLockIsRequired() throws {
        let (root, plan) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let recordsRoot = root.appendingPathComponent("records")
        let runs = recordsRoot.appendingPathComponent("runs")
        try ReleaseRecordArchive.directory(runs.path)
        let original = ReleaseJournalStore(url: root.appendingPathComponent("original.jsonl"))
        let journal = try original.start(plan: plan, runID: UUID().uuidString.lowercased(), at: Date())
        let bytes = try Data(contentsOf: original.url)
        try FileManager.default.createSymbolicLink(at: runs.appendingPathComponent(".publication.lock"), withDestinationURL: original.url)

        ReleaseRecordArchive.$root.withValue(recordsRoot.path) {
            #expect(throws: OpsError.self) { try ReleaseRecordArchive.records() }
            #expect(throws: OpsError.self) {
                try ReleaseRecordArchive.persist(plan: plan, journal: journal, bytes: bytes, original: original.url)
            }
        }
        #expect(!FileManager.default.fileExists(atPath: runs.appendingPathComponent(journal.runID).path))
    }
    @Test("a lost original run restores byte-identical history from an independent checkpoint")
    func lostRunRecovery() throws {
        let (root, plan) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        try ReleaseRecordArchive.$root.withValue(root.path + "/records") {
            let store = ReleaseJournalStore(url: root.appendingPathComponent("original.jsonl"))
            let journal = try store.start(plan: plan, runID: UUID().uuidString.lowercased(), at: Date())
            let startBytes = try Data(contentsOf: store.url)
            let progressed = try store.append(.init(kind: .stepSucceeded, stepID: "adopt-remote-build", evidence: plan.remoteBuild!.evidence), boundTo: plan, at: Date())
            let original = try Data(contentsOf: store.url)
            try ReleaseRecordArchive.persist(plan: plan, journal: journal, bytes: startBytes, original: store.url)
            try startBytes.write(to: store.url)
            #expect(throws: OpsError.self) { try store.load(boundTo: plan) }
            #expect(throws: OpsError.self) { try store.start(plan: plan, runID: journal.runID, at: Date()) }
            try original.write(to: store.url)
            #expect(try ReleaseRecordArchive.records().count == 1)
            #expect(throws: OpsError.self) { try ReleaseRecordArchive.restore(runID: journal.runID, output: root.path + "/duplicate") }
            try FileManager.default.removeItem(at: store.url)
            let restored = try ReleaseRecordArchive.restore(runID: journal.runID, output: root.path + "/recovered")
            #expect(restored.0 == plan && restored.1.runID == journal.runID)
            #expect(restored.1.events.count == progressed.events.count)
            #expect(try Data(contentsOf: root.appendingPathComponent("recovered/release.release-journal.jsonl")) == original)
        }
    }
    @Test("corrupt checkpoint data is refused rather than used to reconstruct history")
    func tamperedBackupFails() throws {
        let (root, plan) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        try ReleaseRecordArchive.$root.withValue(root.path + "/records") {
            let store = ReleaseJournalStore(url: root.appendingPathComponent("original.jsonl"))
            let journal = try store.start(plan: plan, runID: UUID().uuidString.lowercased(), at: Date())
            let records = try ReleaseRecordArchive.records()
            guard case .string(let backup)? = records.first?["backupDirectory"] else { Issue.record("missing backup"); return }
            try Data("corrupt\n".utf8).write(to: URL(fileURLWithPath: backup + "/release.release-journal.jsonl"))
            try FileManager.default.removeItem(at: store.url)
            #expect(throws: (any Error).self) { try ReleaseRecordArchive.restore(runID: journal.runID, output: root.path + "/recovered") }
            #expect(!FileManager.default.fileExists(atPath: root.path + "/recovered/release.release-journal.jsonl"))
        }
    }
    @Test("a missing indexed checkpoint cannot roll the run back, even when the durable journal is also missing",
          arguments: [true, false])
    func missingIndexedCheckpoint(keepDurableJournal: Bool) throws {
        let (root, plan) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        try ReleaseRecordArchive.$root.withValue(root.path + "/records") {
            let store = ReleaseJournalStore(url: root.appendingPathComponent("original.jsonl"))
            let runID = UUID().uuidString.lowercased()
            _ = try store.start(plan: plan, runID: runID, at: Date())
            _ = try store.append(.init(kind: .runCancelled, stepID: plan.steps[0].id), boundTo: plan, at: Date())
            let run = root.appendingPathComponent("records/runs/" + runID)
            let index = run.appendingPathComponent("record.json")
            let indexBefore = try Data(contentsOf: index)
            guard case .object(let metadata) = try CanonicalJSON.value(from: indexBefore),
                  case .string(let backup)? = metadata["backupDirectory"] else { Issue.record("missing backup"); return }
            try FileManager.default.removeItem(atPath: backup)
            try FileManager.default.removeItem(at: store.url)
            if !keepDurableJournal { try FileManager.default.removeItem(at: run.appendingPathComponent(ReleaseRecordArchive.journalFileName)) }
            let output = root.path + "/recovered"
            #expect(throws: OpsError.self) { try ReleaseRecordArchive.restore(runID: runID, output: output) }
            #expect(!FileManager.default.fileExists(atPath: output))
            #expect(try Data(contentsOf: index) == indexBefore)
        }
    }
    @Test("a fully persisted newer checkpoint recovers an interrupted index update")
    func checkpointAheadOfIndex() throws {
        let (root, plan) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        try ReleaseRecordArchive.$root.withValue(root.path + "/records") {
            let store = ReleaseJournalStore(url: root.appendingPathComponent("original.jsonl"))
            let runID = UUID().uuidString.lowercased()
            _ = try store.start(plan: plan, runID: runID, at: Date())
            let index = root.appendingPathComponent("records/runs/" + runID + "/record.json")
            let previousIndex = try Data(contentsOf: index)
            let latest = try store.append(.init(kind: .runCancelled, stepID: plan.steps[0].id), boundTo: plan, at: Date())
            try previousIndex.write(to: index)
            try FileManager.default.removeItem(at: store.url)
            let (_, recovered) = try ReleaseRecordArchive.restore(runID: runID, output: root.path + "/recovered")
            #expect(recovered == latest)
        }
    }

    @Test("a surviving index protects primary reads and writes when the durable journal is missing")
    func indexProtectsPrimaryHistory() throws {
        let (root, plan) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        try ReleaseRecordArchive.$root.withValue(root.path + "/records") {
            let store = ReleaseJournalStore(url: root.appendingPathComponent("original.jsonl"))
            let runID = UUID().uuidString.lowercased()
            let started = try store.start(plan: plan, runID: runID, at: Date())
            let startBytes = try Data(contentsOf: store.url)
            let event = ReleaseJournalAppend(kind: .runCancelled, stepID: plan.steps[0].id)
            _ = try store.append(event, boundTo: plan, at: Date())
            let directory = root.appendingPathComponent("records/runs/" + runID)
            let index = directory.appendingPathComponent("record.json")
            let indexBefore = try Data(contentsOf: index)
            try FileManager.default.removeItem(at: directory.appendingPathComponent(ReleaseRecordArchive.journalFileName))
            try startBytes.write(to: store.url)
            #expect(throws: OpsError.self) { try store.load(boundTo: plan) }
            #expect(throws: OpsError.self) { try store.append(event, boundTo: plan, at: Date()) }
            #expect(throws: OpsError.self) { try ReleaseRecordArchive.persist(plan: plan, journal: started, bytes: startBytes, original: store.url) }
            #expect(try Data(contentsOf: store.url) == startBytes)
            try FileManager.default.removeItem(at: store.url)
            #expect(throws: OpsError.self) { try store.start(plan: plan, runID: runID, at: Date()) }
            #expect(!FileManager.default.fileExists(atPath: store.url.path))
            #expect(try Data(contentsOf: index) == indexBefore)
        }
    }

    @Test("a matching index and checkpoint cannot hide a newer durable journal")
    func durableHistoryAheadOfBackups() throws {
        let (root, plan) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        try ReleaseRecordArchive.$root.withValue(root.path + "/records") {
            let store = ReleaseJournalStore(url: root.appendingPathComponent("original.jsonl"))
            let runID = UUID().uuidString.lowercased()
            _ = try store.start(plan: plan, runID: runID, at: Date())
            let index = root.appendingPathComponent("records/runs/" + runID + "/record.json")
            let firstIndex = try Data(contentsOf: index)
            _ = try store.append(.init(kind: .runCancelled, stepID: plan.steps[0].id), boundTo: plan, at: Date())
            guard case .object(let latest) = try CanonicalJSON.value(from: Data(contentsOf: index)),
                  case .string(let backup)? = latest["backupDirectory"] else { Issue.record("missing backup"); return }
            try FileManager.default.removeItem(atPath: backup)
            try firstIndex.write(to: index)
            try FileManager.default.removeItem(at: store.url)
            let output = root.path + "/recovered"
            #expect(throws: OpsError.self) { try ReleaseRecordArchive.restore(runID: runID, output: output) }
            #expect(!FileManager.default.fileExists(atPath: output))
            #expect(try Data(contentsOf: index) == firstIndex)
        }
    }
    @Test("directory() refuses a symlink component without writing through it")
    func symlinkRootRefused() throws {
        let (root, _) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createSymbolicLink(atPath: root.path + "/redirect", withDestinationPath: root.path)
        #expect(throws: OpsError.self) { try ReleaseRecordArchive.directory(root.path + "/redirect/records") }
        #expect(!FileManager.default.fileExists(atPath: root.path + "/records"))
    }

    @Test("missing active index refuses recovery and another live journal cannot claim a run")
    func activeOwnershipRequired() throws {
        let (root, plan) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        try ReleaseRecordArchive.$root.withValue(root.path + "/records") {
            let store = ReleaseJournalStore(url: root.appendingPathComponent("original.jsonl"))
            let journal = try store.start(plan: plan, runID: UUID().uuidString.lowercased(), at: Date())
            let bytes = try Data(contentsOf: store.url)
            #expect(throws: OpsError.self) {
                try ReleaseRecordArchive.persist(plan: plan, journal: journal, bytes: bytes, original: root.appendingPathComponent("second.jsonl"))
            }
            try FileManager.default.removeItem(at: store.url)
            try FileManager.default.removeItem(atPath: root.path + "/records/runs/" + journal.runID + "/record.json")
            #expect(throws: OpsError.self) { try ReleaseRecordArchive.restore(runID: journal.runID, output: root.path + "/recovered") }
            #expect(!FileManager.default.fileExists(atPath: root.path + "/recovered/release.release-journal.jsonl"))
        }
    }

    @Test("an unusable record root stops a journal start before the primary commit")
    func unusableRootRefusedBeforeCommit() throws {
        let (root, plan) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        try Data("unwritable record root".utf8).write(to: root.appendingPathComponent("not-a-directory"))
        let store = ReleaseJournalStore(url: root.appendingPathComponent("original.jsonl"))
        ReleaseRecordArchive.$root.withValue(root.path + "/not-a-directory") {
            #expect(throws: OpsError.self) { try store.start(plan: plan, runID: UUID().uuidString.lowercased(), at: Date()) }
        }
        #expect(!FileManager.default.fileExists(atPath: store.url.path))
        try FileManager.default.createDirectory(atPath: root.path + "/shared", withIntermediateDirectories: false, attributes: [.posixPermissions: 0o777])
        try FileManager.default.setAttributes([.posixPermissions: 0o777], ofItemAtPath: root.path + "/shared")
        ReleaseRecordArchive.$root.withValue(root.path + "/shared") {
            #expect(throws: OpsError.self) { try store.start(plan: plan, runID: UUID().uuidString.lowercased(), at: Date()) }
        }
        #expect(!FileManager.default.fileExists(atPath: store.url.path))
    }

    @Test("a failed backup is reported after primary commit instead of claiming durable success")
    func backupFailureIsVisible() throws {
        let (root, plan) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let runID = UUID().uuidString.lowercased()
        let run = root.path + "/records/runs/" + runID
        try FileManager.default.createDirectory(atPath: run, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        for path in [root.path + "/records", root.path + "/records/runs"] { try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path) }
        _ = try SecureLocalFile.publishPrivate(Data("conflicting plan".utf8), at: run + "/release.release-plan.json", replacingExisting: false)
        let store = ReleaseJournalStore(url: root.appendingPathComponent("original.jsonl"))
        ReleaseRecordArchive.$root.withValue(root.path + "/records") {
            #expect(throws: OpsError.self) { try store.start(plan: plan, runID: runID, at: Date()) }
        }
        #expect(try store.load(boundTo: plan).events.count == 1)
    }

    @Test("an owner-chosen root through a symlink, trailing slash or readable mode is resolved and keeps Pellar's tree private")
    func ownerChosenRootResolved() throws {
        let (root, plan) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(atPath: root.path + "/real/records", withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.path + "/real/records")
        try FileManager.default.createSymbolicLink(atPath: root.path + "/link", withDestinationPath: root.path + "/real")
        let configured = root.path + "/link//records/"
        #expect(ReleaseRecordArchive.resolvedLocation(configured) == root.path + "/real/records")
        #expect(ReleaseRecordArchive.resolvedLocation(root.path + "/link/absent/./records") == root.path + "/real/absent/records")
        try ReleaseRecordArchive.$root.withValue(ReleaseRecordArchive.resolvedLocation(configured)) {
            let store = ReleaseJournalStore(url: root.appendingPathComponent("original.jsonl"))
            let journal = try store.start(plan: plan, runID: UUID().uuidString.lowercased(), at: Date())
            _ = try store.append(.init(kind: .stepSucceeded, stepID: "adopt-remote-build", evidence: plan.remoteBuild!.evidence), boundTo: plan, at: Date())
            #expect(try ReleaseRecordArchive.records().map { $0["runID"] } == [.string(journal.runID)])
            let runs = try FileManager.default.attributesOfItem(atPath: root.path + "/real/records/runs")
            #expect((runs[.posixPermissions] as? NSNumber)?.intValue == 0o700)
            try FileManager.default.removeItem(at: store.url)
            _ = try ReleaseRecordArchive.restore(runID: journal.runID, output: ReleaseRecordArchive.resolvedLocation(root.path + "/link/restored/"))
            #expect(FileManager.default.fileExists(atPath: root.path + "/real/restored/release.release-journal.jsonl"))
        }
    }

    @Test("restoring an unknown run creates nothing and listing survives stray and incomplete entries")
    func unknownRestoreAndTolerantListing() throws {
        let (root, plan) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        try ReleaseRecordArchive.$root.withValue(root.path + "/records") {
            let store = ReleaseJournalStore(url: root.appendingPathComponent("original.jsonl"))
            let journal = try store.start(plan: plan, runID: UUID().uuidString.lowercased(), at: Date())
            let unknown = UUID().uuidString.lowercased()
            #expect(throws: OpsError.self) { try ReleaseRecordArchive.restore(runID: unknown, output: root.path + "/recovered") }
            #expect(!FileManager.default.fileExists(atPath: root.path + "/records/runs/" + unknown))
            #expect(!FileManager.default.fileExists(atPath: root.path + "/records/backups/" + unknown))
            #expect(!FileManager.default.fileExists(atPath: root.path + "/recovered"))
            let incomplete = UUID().uuidString.lowercased()
            try FileManager.default.createDirectory(atPath: root.path + "/records/runs/" + incomplete, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            try Data().write(to: URL(fileURLWithPath: root.path + "/records/runs/.DS_Store"))
            try Data().write(to: URL(fileURLWithPath: root.path + "/records/backups/" + journal.runID + "/.DS_Store"))
            let records = try ReleaseRecordArchive.records()
            #expect(records.count == 2)
            #expect(records.contains { $0["runID"] == .string(journal.runID) && $0["planHash"] == .string(plan.planHash) })
            #expect(records.contains { $0["runID"] == .string(incomplete) && $0["status"] == "incomplete" && $0["hasBackup"] == false })
            try FileManager.default.removeItem(at: store.url)
            let restored = try ReleaseRecordArchive.restore(runID: journal.runID, output: root.path + "/recovered")
            #expect(restored.1.runID == journal.runID)
        }
    }

    @Test("the configured root is used as pinned: a symlink or replaceable ancestor is refused before commit")
    func pinnedRootNotReResolved() throws {
        let (root, plan) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(atPath: root.path + "/real", withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try FileManager.default.createSymbolicLink(atPath: root.path + "/link", withDestinationPath: root.path + "/real")
        try FileManager.default.createDirectory(atPath: root.path + "/open", withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o777], ofItemAtPath: root.path + "/open")
        let store = ReleaseJournalStore(url: root.appendingPathComponent("original.jsonl"))
        for configured in [root.path + "/link/records", root.path + "/open/records"] {
            ReleaseRecordArchive.$root.withValue(configured) {
                #expect(throws: OpsError.self) { try store.start(plan: plan, runID: UUID().uuidString.lowercased(), at: Date()) }
            }
            #expect(!FileManager.default.fileExists(atPath: store.url.path))
        }
        #expect(!FileManager.default.fileExists(atPath: root.path + "/real/records"))
        ReleaseRecordArchive.$root.withValue(root.path + "/open/nested/records") {
            #expect(throws: OpsError.self) { try store.start(plan: plan, runID: UUID().uuidString.lowercased(), at: Date()) }
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path + "/open").isEmpty)
    }

    @Test("restoring an unknown run with an absent record root creates nothing")
    func unknownRestoreCreatesNoRoot() throws {
        let (root, _) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        ReleaseRecordArchive.$root.withValue(root.path + "/home/Library/Application Support/Pellar/ReleaseRecords") {
            #expect(throws: OpsError.self) { try ReleaseRecordArchive.restore(runID: UUID().uuidString.lowercased(), output: root.path + "/recovered") }
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }

    @Test("restore applies the same usable-root check as journal writes")
    func restoreRequiresUsableRoot() throws {
        let (root, plan) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let records = root.path + "/records"
        try ReleaseRecordArchive.$root.withValue(records) {
            let store = ReleaseJournalStore(url: root.appendingPathComponent("original.jsonl"))
            let journal = try store.start(plan: plan, runID: UUID().uuidString.lowercased(), at: Date())
            try FileManager.default.removeItem(at: store.url)
            try FileManager.default.setAttributes([.posixPermissions: 0o777], ofItemAtPath: records)
            #expect(throws: OpsError.self) { try ReleaseRecordArchive.restore(runID: journal.runID, output: root.path + "/recovered") }
            #expect(!FileManager.default.fileExists(atPath: root.path + "/recovered"))
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: records)
            #expect(try ReleaseRecordArchive.restore(runID: journal.runID, output: root.path + "/recovered").1.runID == journal.runID)
        }
    }
}
