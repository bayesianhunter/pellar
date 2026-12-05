import CryptoKit
import Darwin
import Foundation

/// Only CLI operations opt into automatic durable records. Core callers can
/// select a private fixture root without touching the machine's release data.
public enum ReleaseRecordArchive {
    @TaskLocal public static var root: String?
    /// Where records live under HOME unless `PELLAR_RECORDS_DIRECTORY` says otherwise.
    public static let defaultRelativeRoot = "Library/Application Support/Pellar/ReleaseRecords"

    public static let planFileName = "release.release-plan.json"
    public static let journalFileName = "release.release-journal.jsonl"
    /// Also the release journal's read bound: a journal its record copy cannot hold is unusable.
    public static let maximumRecordBytes = 64 * 1_024 * 1_024

    /// Locations under Pellar's control must be private (0700). A location the
    /// owner chose, such as the record root, may be readable by others but never
    /// writable by them; everything Pellar keeps inside it is still private.
    public static func directory(_ path: String, ownerChosen: Bool = false, createIfMissing: Bool = true) throws {
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        guard path.hasPrefix("/"), !components.dropFirst().contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else { throw failure("Record paths must be absolute and normalized.") }
        var current = ""
        for component in components.dropFirst() {
            current += "/" + component
            var info = stat()
            if lstat(current, &info) != 0 {
                guard errno == ENOENT, createIfMissing else { throw failure("Cannot inspect release record directory.") }
                guard mkdir(current, 0o700) == 0 || errno == EEXIST,
                      lstat(current, &info) == 0 else { throw failure("Cannot create private record directory.") }
            }
            guard info.st_mode & S_IFMT == S_IFDIR else { throw failure("Record directory components must not be symlinks: \(current)") }
        }
        var info = stat()
        guard lstat(path, &info) == 0, info.st_uid == geteuid(), info.st_mode & (ownerChosen ? 0o022 : 0o077) == 0 else {
            throw failure(ownerChosen ? "Directory \(path) must be owned by the current user and not writable by others."
                : "Record directory must be private and owned by the current user.")
        }
    }

    /// Resolves an owner-chosen location once, when it is configured: redundant
    /// slashes go, and symlinks owned by the current user or root are followed
    /// (for example /tmp or a linked HOME). Anything else, including a link
    /// owned by another user, returns the input unchanged so `directory`
    /// refuses it. Later code uses the pinned result through `directory`'s
    /// symlink-refusing walk and never resolves it again.
    public static func resolvedLocation(_ path: String) -> String {
        guard path.hasPrefix("/"), !path.contains("\0") else { return path }
        var pending = path.split(separator: "/").map(String.init)
        guard !pending.contains("..") else { return path }
        var resolved: [String] = [], links = 0
        while !pending.isEmpty {
            let component = pending.removeFirst()
            if component.isEmpty || component == "." { continue }
            if component == ".." { _ = resolved.popLast(); continue }
            let candidate = "/" + (resolved + [component]).joined(separator: "/")
            var info = stat()
            guard lstat(candidate, &info) == 0 else {
                let rest = pending.filter { !$0.isEmpty && $0 != "." }
                guard errno == ENOENT, !rest.contains("..") else { return path }
                return "/" + (resolved + [component] + rest).joined(separator: "/")
            }
            if info.st_mode & S_IFMT == S_IFLNK {
                guard info.st_uid == geteuid() || info.st_uid == 0, links < 32 else { return path }
                links += 1
                var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
                let count = readlink(candidate, &buffer, Int(PATH_MAX))
                guard count > 0 else { return path }
                let target = String(decoding: buffer[0..<count].map { UInt8(bitPattern: $0) }, as: UTF8.self)
                if target.hasPrefix("/") { resolved = [] }
                pending = target.split(separator: "/").map(String.init) + pending
                continue
            }
            resolved.append(component)
        }
        return "/" + resolved.joined(separator: "/")
    }

    /// Called before a primary journal write so an unusable record root stops
    /// the command before anything is committed.
    public static func requireUsableRoot() throws { _ = try usableRoot() }

    /// The root is used exactly as configured; callers resolve it once with
    /// `resolvedLocation`. Ancestors must not let another user replace a
    /// component: each existing one is owned by the current user or root, and
    /// one that others can write must be sticky. Checked before `directory`
    /// creates anything; missing ancestors are created private by Pellar.
    private static func usableRoot() throws -> String? {
        guard let root else { return nil }
        do {
            var ancestor = ""
            for component in root.split(separator: "/").dropLast() {
                ancestor += "/" + component
                var info = stat()
                if lstat(ancestor, &info) != 0 {
                    guard errno == ENOENT else { throw failure("Cannot inspect \(ancestor).") }
                    break
                }
                guard info.st_uid == geteuid() || info.st_uid == 0, info.st_mode & 0o022 == 0 || info.st_mode & S_ISVTX != 0 else {
                    throw failure("Ancestor \(ancestor) can be replaced by another user.")
                }
            }
            try directory(root, ownerChosen: true)
        } catch let error as OpsError {
            throw failure("The release record directory \(root) is unusable: \(error.message) Set PELLAR_RECORDS_DIRECTORY to a directory you own that others cannot write.")
        }
        return root
    }

    public static func persist(plan: ReleasePlan, journal: ReleaseJournal, bytes: Data, original: URL) throws {
        guard let root = try usableRoot() else { return }
        let runs = root + "/runs", run = runs + "/" + journal.runID
        func persistRun() throws {
            try directory(run)
            try withRunLock(run) {
                try persistLocked(plan: plan, journal: journal, bytes: bytes, original: original, root: root, run: run)
            }
        }
        if try exists(run) {
            try persistRun()
        } else {
            try directory(runs)
            try withRecordLock(runs + "/.publication.lock", persistRun)
        }
    }

    private static func withRunLock<T>(_ run: String, body: () throws -> T) throws -> T {
        try withRecordLock(run + "/record.lock", body)
    }

    private static func withRecordLock<T>(_ path: String, _ body: () throws -> T) throws -> T {
        let fd = open(path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw failure("Cannot lock durable release record.") }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(), info.st_mode & 0o077 == 0,
              flock(fd, LOCK_EX) == 0 else { throw failure("Invalid durable release record lock.") }
        defer { flock(fd, LOCK_UN) }
        return try body()
    }

    private static func persistLocked(plan: ReleasePlan, journal: ReleaseJournal, bytes: Data, original: URL, root: String, run: String) throws {
        let record = try readIndex(run)
        if let record,
           case .string(let active)? = record["originalJournalPath"], active != original.path,
           FileManager.default.fileExists(atPath: active) {
            throw failure("Another active journal owns this run. Resume that journal instead.")
        }
        let planBytes = try CanonicalJSON.data(for: plan)
        let journalPath = run + "/" + journalFileName
        if let current = try read(journalPath) {
            _ = try ReleaseJournalStore.decode(current, boundTo: plan)
            if current.starts(with: bytes), current != bytes { return }
            guard bytes.starts(with: current) else { throw failure("Durable journal diverges from this run; no record was overwritten.") }
        }
        if let record { try requireIndexedHistory(record, plan: plan, journal: journal, bytes: bytes, root: root) }
        _ = try immutable(planBytes, path: run + "/" + planFileName)
        guard let head = journal.events.last else { throw failure("Cannot archive an empty journal.") }
        let backup = root + "/backups/" + journal.runID + "/" + String(head.sequence) + "-" + head.eventHash
        try directory(backup)
        _ = try immutable(planBytes, path: backup + "/" + planFileName)
        _ = try immutable(bytes, path: backup + "/" + journalFileName)
        let manifest = recordMetadata(plan: plan, head: head, bytes: bytes, original: original.path, backup: backup)
        let metadata = try CanonicalJSON.data(for: JSONValue.object(manifest))
        if let previous = try read(backup + "/manifest.json") {
            guard case .object(var old) = try CanonicalJSON.value(from: previous) else { throw failure("Invalid backup metadata.") }
            old["originalJournalPath"] = manifest["originalJournalPath"]
            guard old == manifest else { throw failure("Immutable backup metadata differs.") }
        } else { _ = try immutable(metadata, path: backup + "/manifest.json") }
        try SecureLocalFile.writePrivate(bytes, to: journalPath)
        try SecureLocalFile.writePrivate(metadata, to: run + "/record.json")
    }

    private static func recordMetadata(plan: ReleasePlan, head: ReleaseJournalEvent, bytes: Data,
                                       original: String, backup: String) -> [String: JSONValue] {
        [
            "runID": .string(head.runID), "planHash": .string(plan.planHash),
            "journalSHA256": .string(hash(bytes)), "journalHead": .string(head.eventHash),
            "sequence": .int(head.sequence), "appID": .string(plan.app.id),
            "marketingVersion": .string(plan.release.marketingVersion), "build": .string(plan.release.build),
            "originalJournalPath": .string(original), "backupDirectory": .string(backup),
        ]
    }

    private static func readIndex(_ run: String) throws -> [String: JSONValue]? {
        guard let metadata = try read(run + "/record.json") else { return nil }
        guard case .object(let record) = try CanonicalJSON.value(from: metadata) else { throw failure("Invalid active release index.") }
        return record
    }

    private static func requireIndexedHistory(_ record: [String: JSONValue], plan: ReleasePlan, journal: ReleaseJournal,
                                              bytes: Data, root: String) throws {
        let mismatch = failure("The journal is older than or diverges from its active index. Restore the latest checkpoint before resuming.")
        guard case .int(let sequence)? = record["sequence"], sequence > 0, sequence <= journal.events.count,
              case .string(let original)? = record["originalJournalPath"], original.hasPrefix("/"), !original.contains("\0") else { throw mismatch }
        let head = journal.events[sequence - 1]
        let backup = root + "/backups/" + journal.runID + "/" + String(sequence) + "-" + head.eventHash
        // The canonical journal is newline-delimited. Hash exactly the prefix recorded by the index.
        var end = bytes.endIndex
        for _ in sequence..<journal.events.count {
            guard end > bytes.startIndex, let delimiter = bytes[..<bytes.index(before: end)].lastIndex(of: 0x0A) else { throw mismatch }
            end = bytes.index(after: delimiter)
        }
        guard record == recordMetadata(plan: plan, head: head, bytes: bytes[..<end], original: original, backup: backup) else { throw mismatch }
    }

    public static func validateCurrent(plan: ReleasePlan, journal: ReleaseJournal, bytes: Data, original: URL) throws {
        guard let root else { return }
        let run = root + "/runs/" + journal.runID
        guard FileManager.default.fileExists(atPath: run) else { return }
        try directory(run)
        try withRunLock(run) {
            if let current = try read(run + "/" + journalFileName) {
                _ = try ReleaseJournalStore.decode(current, boundTo: plan)
                guard bytes.starts(with: current) else { throw failure("The primary journal is older than or diverges from its durable record. Restore the latest checkpoint before resuming.") }
            }
            if let record = try readIndex(run) {
                try requireIndexedHistory(record, plan: plan, journal: journal, bytes: bytes, root: root)
                if case .string(let active)? = record["originalJournalPath"], active != original.path,
                   FileManager.default.fileExists(atPath: active) {
                    throw failure("Another active journal owns this run. Resume that journal instead.")
                }
            }
        }
    }

    /// One unreadable run must not hide the others: it is listed with
    /// `status: incomplete` and the reason instead of failing the listing.
    public static func records() throws -> [[String: JSONValue]] {
        guard let root else { throw failure("Release record directory is not configured.") }
        let path = root + "/runs"
        guard try exists(path) else { return [] }
        try directory(path, createIfMissing: false)
        let entries = try withRecordLock(path + "/.publication.lock") { try visibleEntries(path) }
        return entries.map { id in
            let run = path + "/" + id
            do {
                guard UUID(uuidString: id)?.uuidString.lowercased() == id else { throw failure("Not a canonical run identity.") }
                try directory(run, createIfMissing: false)
                return try withRunLock(run) {
                    guard let data = try read(run + "/record.json"), case .object(let value) = try CanonicalJSON.value(from: data) else { throw failure("Record index is missing or malformed.") }
                    return value
                }
            } catch {
                let backup = root + "/backups/" + id
                return ["runID": .string(id), "status": "incomplete", "runDirectory": .string(run),
                        "reason": .string((error as? OpsError)?.message ?? "Record entry is unreadable."),
                        "hasBackup": .bool(((try? exists(backup)) == true) && ((try? visibleEntries(backup))?.isEmpty == false))]
            }
        }
    }

    public static func restore(runID: String, output: String) throws -> (ReleasePlan, ReleaseJournal) {
        guard UUID(uuidString: runID)?.uuidString.lowercased() == runID else { throw failure("Select one canonical run ID.") }
        guard let root else { throw failure("Release record directory is not configured.") }
        let run = root + "/runs/" + runID
        guard try exists(run), try exists(root + "/backups/" + runID) else {
            throw failure("No durable record and backup exist for run \(runID); nothing was restored or created.")
        }
        _ = try usableRoot()
        try directory(run)
        return try withRunLock(run) {
            try restoreLocked(runID: runID, output: output, root: root, run: run)
        }
    }

    private static func restoreLocked(runID: String, output: String, root: String, run: String) throws -> (ReleasePlan, ReleaseJournal) {
        let base = root + "/backups/" + runID
        try directory(base)
        guard let record = try readIndex(run),
              case .string(let original)? = record["originalJournalPath"], original.hasPrefix("/"), !original.contains("\0") else {
            throw failure("The active record index is missing or inconsistent; refusing to create a second active journal.")
        }
        var indexedCheckpointFound = false
        var candidates: [(ReleasePlan, ReleaseJournal, Data)] = []
        for name in try visibleEntries(base) {
            let path = base + "/" + name
            try directory(path)
            guard let planData = try read(path + "/" + planFileName), let bytes = try read(path + "/" + journalFileName),
                  let metadata = try read(path + "/manifest.json"), case .object(let manifest) = try CanonicalJSON.value(from: metadata) else {
                throw failure("A backup checkpoint is incomplete; no history was restored.")
            }
            let plan = try ReleasePlanFile.decodePlan(planData)
            let journal = try ReleaseJournalStore.decode(bytes, boundTo: plan)
            guard journal.runID == runID, let head = journal.events.last, name == "\(head.sequence)-\(head.eventHash)",
                  case .string(let source)? = manifest["originalJournalPath"], source.hasPrefix("/"), !source.contains("\0"),
                  manifest == recordMetadata(plan: plan, head: head, bytes: bytes, original: source, backup: path) else {
                throw failure("Backup checksum or identity mismatch.")
            }
            var index = manifest
            index["originalJournalPath"] = .string(original)
            if index == record { indexedCheckpointFound = true }
            candidates.append((plan, journal, bytes))
        }
        candidates.sort { $0.1.events.count < $1.1.events.count }
        guard let latest = candidates.last else { throw failure("No complete release backup exists.") }
        for candidate in candidates {
            guard candidate.0 == latest.0, latest.2.starts(with: candidate.2) else { throw failure("Backup histories diverge; refusing automatic selection.") }
        }
        guard indexedCheckpointFound else {
            throw failure("The active index has no matching verified checkpoint; refusing to roll back release history.")
        }
        let planBytes = try CanonicalJSON.data(for: latest.0)
        if let activePlan = try read(run + "/" + planFileName), activePlan != planBytes {
            throw failure("The durable plan differs from its backup.")
        }
        if let durable = try read(run + "/" + journalFileName) {
            _ = try ReleaseJournalStore.decode(durable, boundTo: latest.0)
            guard latest.2.starts(with: durable) else { throw failure("The durable history is newer than or diverges from its backups.") }
        }
        if try exists(original) {
            throw failure("The original run still exists. Resume it instead of creating a second active journal.")
        }
        try directory(output, ownerChosen: true)
        let planPath = output + "/" + planFileName, journalPath = output + "/" + journalFileName
        guard try !exists(planPath), try !exists(journalPath) else { throw failure("Restore destination already contains a run.") }
        _ = try immutable(planBytes, path: planPath)
        _ = try immutable(latest.2, path: journalPath)
        try persistLocked(plan: latest.0, journal: latest.1, bytes: latest.2, original: URL(fileURLWithPath: journalPath), root: root, run: run)
        return (latest.0, latest.1)
    }

    /// Finder and other tools leave dotfiles such as .DS_Store; Pellar never names an entry with a leading dot.
    private static func visibleEntries(_ path: String) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: path).filter { !$0.hasPrefix(".") }.sorted()
    }
    private static func exists(_ path: String) throws -> Bool {
        var info = stat()
        if lstat(path, &info) == 0 { return true }
        guard errno == ENOENT else { throw failure("Cannot inspect release record path.") }
        return false
    }
    private static func read(_ path: String) throws -> Data? {
        try SecureLocalFile.readBoundedRegularFileIfPresent(at: path, maximumBytes: maximumRecordBytes,
                                                          requiresPrivateOwnership: true, subject: "Release record")
    }
    @discardableResult private static func immutable(_ data: Data, path: String) throws -> Bool {
        if let previous = try read(path) { guard previous == data else { throw failure("Immutable release record differs.") }; return false }
        let published = try SecureLocalFile.publishPrivate(data, at: path, replacingExisting: false)
        if !published, try read(path) != data { throw failure("Release record changed during publication.") }
        return published
    }
    private static func hash(_ bytes: Data) -> String { SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined() }
    private static func failure(_ message: String) -> OpsError { .init(code: .configurationError, message: message) }
}
