import ArgumentParser
import CryptoKit
import Darwin
import Foundation
import PellarASC
import PellarCore
import PellarExecution

public struct UninstallCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "uninstall",
        abstract: "List or purge Pellar's own data before removing the installation. Only files Pellar recognizes are removed.")
    @OptionGroup public var global: GlobalOptions
    @Flag(help: "Permanently remove Pellar's recognized configuration, records, caches and created review logins. Refuses while anything unrecognized is inside Pellar's folders.")
    var purge = false
    public init() {}

    public func run() throws {
        let environment = ASCOverrides.effectiveEnvironment
        let store = try UninstallStorage(home: environment["HOME"])
        let paths = try store.existingPaths()
        let external = store.externalOverrides(environment)
        let inventory = store.inventory(of: paths, environment: environment)
        let derivedData = store.xcodeDerivedData()
        if purge {
            guard inventory.unrecognized.isEmpty, inventory.openRuns.isEmpty else {
                throw OpsError(code: .configurationError,
                    message: "Uninstall stopped before cleanup. Move unrecognized files or keys out of Pellar's folders and inspect the next action for each unfinished run.",
                    details: ["unrecognized": .array(inventory.unrecognized.map(JSONValue.string)),
                              "openRuns": .array(inventory.openRuns.map(JSONValue.object))])
            }
            try store.remove(inventory)
            if let removeReviewLogins = UninstallStorage.removeReviewLogins { try removeReviewLogins() }
            else { try ReviewLoginCredentialStore.purgeCreated() }
        }
        var human = [purge ? "Purged Pellar's data and the review logins it created. Nothing unrecognized was touched." :
            "Pellar data found. Run pellar uninstall --purge to remove it and Pellar-created review logins before uninstalling the executable. Only files Pellar recognizes are removed; key files never are."] + paths
        if !purge {
            human += inventory.files.map { "Verified file: \($0.path)" }
            human += inventory.unrecognized.map { "Not recognized as Pellar's (move it before purging): \($0)" }
            human += inventory.openRuns.compactMap { row in
                guard case .string(let path)? = row["path"] else { return nil }
                guard case .object(let action)? = row["nextAction"] else { return "Unfinished: " + path }
                if case .array(let argv)? = action["command"] {
                    let command = argv.compactMap { if case .string(let arg) = $0 { arg } else { nil } }
                    return "Unfinished: " + path + "\n  " + InitSetupFlow.argv(command)
                }
                if case .string(let reason)? = action["reason"] { return "Unfinished: " + path + "\n  " + reason }
                return "Unfinished: " + path
            }
        }
        human += external.keys.sorted().map { "External setting \($0): \(external[$0]!)" }
        human += derivedData.map { "Xcode build data, kept; delete it yourself if no longer needed: \($0)" }
        human += inventory.retainedCredentialDirectories.map { "Apple Ads credentials kept: \($0)" }
        human += inventory.retainedBuildArtifacts.map { "Build artifact, kept: \($0)" }
        ASCCommandSupport.emit(subcommand: "uninstall", data: [
            "purged": .bool(purge), "managedPaths": .array(paths.map(JSONValue.string)),
            "verifiedFiles": .array(inventory.files.map { .string($0.path) }),
            "unrecognized": .array(inventory.unrecognized.map(JSONValue.string)),
            "openRuns": .array(inventory.openRuns.map(JSONValue.object)),
            "externalOverrides": .object(external.mapValues(JSONValue.string)),
            "xcodeDerivedData": .array(derivedData.map(JSONValue.string)),
            "retainedCredentialDirectories": .array(inventory.retainedCredentialDirectories.map(JSONValue.string)),
            "retainedBuildArtifacts": .array(inventory.retainedBuildArtifacts.map(JSONValue.string)),
        ], human: human)
    }
}

struct UninstallInventory {
    var files: [UninstallEntry] = []
    var directories: [UninstallEntry] = []
    var unrecognized: [String] = []
    var openRuns: [[String: JSONValue]] = []
    var retainedCredentialDirectories: [String] = []
    var retainedBuildArtifacts: [String] = []
    var recordedJournalPaths: [String: Set<String>] = [:]
}

struct UninstallEntry {
    let name: String
    let path: String
    let metadata: stat
    var verifiedDigest: SHA256.Digest?

    var isFile: Bool { metadata.st_mode & S_IFMT == S_IFREG && metadata.st_nlink == 1 }
    var isDirectory: Bool { metadata.st_mode & S_IFMT == S_IFDIR }
    var owned: Bool { metadata.st_uid == geteuid() }
    var isEmptyFile: Bool { isFile && metadata.st_size == 0 }
    var isLock: Bool { name.hasSuffix(".lock") || (path as NSString).deletingLastPathComponent.hasSuffix("/setup-locks") }

    func matches(_ current: stat) -> Bool {
        matchesAfterRename(current) && metadata.st_ctimespec.tv_sec == current.st_ctimespec.tv_sec
            && metadata.st_ctimespec.tv_nsec == current.st_ctimespec.tv_nsec
    }

    // Renaming changes ctime. The open descriptor pins the inode across that move.
    func matchesAfterRename(_ current: stat) -> Bool {
        identityMatches(current) && metadata.st_nlink == current.st_nlink && metadata.st_size == current.st_size
            && metadata.st_mtimespec.tv_sec == current.st_mtimespec.tv_sec
            && metadata.st_mtimespec.tv_nsec == current.st_mtimespec.tv_nsec
    }

    func identityMatches(_ current: stat) -> Bool {
        metadata.st_dev == current.st_dev && metadata.st_ino == current.st_ino
            && metadata.st_mode == current.st_mode && metadata.st_uid == current.st_uid
    }
}

struct UninstallStorage {
    @TaskLocal static var removeReviewLogins: (@Sendable () throws -> Void)?

    private let home: String
    private static let managed = [".config/pellar", "Library/Application Support/Pellar", "Library/Caches/Pellar"]
    /// Statuses with nothing left to resume. A plan without a journal beside it
    /// is not here: its run may use a journal kept elsewhere.
    private static let finished: Set<String> = [
        "complete", "complete_with_non_applicable_ordering", "completed", "cancelled", "http_succeeded", "http_rejected",
    ]

    init(home: String?) throws {
        guard let home, home.hasPrefix("/"), !home.contains("\0"), let resolved = realpath(home, nil) else {
            throw OpsError(code: .configurationError, message: "An accessible home directory is required to uninstall Pellar data.")
        }
        defer { free(resolved) }
        self.home = String(cString: resolved)
        guard self.home != "/", try Self.owned(self.home, allowLink: false) else {
            throw OpsError(code: .configurationError, message: "Uninstall requires a home directory owned by the current user.")
        }
    }

    /// A parent such as `~/.config` may be the user's own symlink; Pellar's directories may not.
    func existingPaths() throws -> [String] {
        try Self.managed.compactMap { relative in
            let components = relative.split(separator: "/")
            var path = home
            for (index, component) in components.enumerated() {
                path += "/" + component
                guard try Self.owned(path, allowLink: index < components.count - 1) else { return nil }
            }
            return path
        }
    }

    func externalOverrides(_ environment: [String: String]) -> [String: String] {
        let managedPaths = Self.managed.map { home + "/" + $0 }
        return environment.filter { name, value in
            [LocalConfiguration.environmentKey, "PELLAR_RECORDS_DIRECTORY", "PELLAR_REGISTRY_DIR"].contains(name)
                && !value.isEmpty && !managedPaths.contains(where: { value == $0 || value.hasPrefix($0 + "/") })
        }
    }

    /// Xcode's own build output in the DerivedData folders Pellar names. Their
    /// contents are Xcode's, so they are listed, never removed.
    func xcodeDerivedData() -> [String] {
        let parent = home + "/Library/Developer/Xcode/DerivedData"
        var ignored = UninstallInventory()
        return Self.entries(parent, into: &ignored).filter {
            $0.isDirectory && $0.name.hasPrefix("Pellar-") && Self.isDigest(String($0.name.dropFirst(7)))
        }.map(\.path)
    }

    func inventory(of paths: [String], environment: [String: String]) -> UninstallInventory {
        var result = UninstallInventory()
        let keys = Self.keyReferences(environment, defaultHome: home)
        for root in paths {
            let parent = (root as NSString).deletingLastPathComponent
            guard let resolvedParent = Self.resolved(parent) else { result.unrecognized.append(root); continue }
            let physical = resolvedParent + "/" + (root as NSString).lastPathComponent
            for entry in Self.entries(physical, into: &result) {
                switch (String(root.dropFirst(home.count + 1)), entry.name) {
                case (".config/pellar", "apple-ads") where entry.isDirectory:
                    let files = Self.entries(entry.path, into: &result)
                    let names: Set<String> = ["private-key.pem", "public-key.pem", "identifiers.txt"]
                    if entry.metadata.st_mode & 0o077 == 0,
                       files.contains(where: { $0.name == "private-key.pem" && $0.metadata.st_mode & 0o077 == 0 }),
                       files.allSatisfy({ $0.isFile && names.contains($0.name) }) {
                        result.retainedCredentialDirectories.append(entry.path)
                    } else {
                        result.unrecognized.append(entry.path)
                    }
                case (".config/pellar", "projects") where entry.isDirectory:
                    Self.leaves(entry.path, into: &result) { file in
                        let name = Self.stagedTarget(file.name) ?? file.name
                        guard name.hasSuffix(".json"), file.isFile else { return false }
                        let id = String(name.dropLast(5))
                        return (try? ReleaseProjectRegistry.readDescriptor(id: id, at: file.path)) != nil
                    }
                case (".config/pellar", "setup-locks") where entry.isDirectory:
                    Self.leaves(entry.path, into: &result) { $0.isEmptyFile && Self.isDigest($0.name) }
                case (".config/pellar", ".pellar-access") where entry.isDirectory:
                    let config = try? LocalConfiguration.path(environment: ["HOME": environment["HOME"] ?? home])
                    Self.classifyAccess(entry.path, config: config ?? root + "/config.json", into: &result)
                case (".config/pellar", "config.json.lock") where entry.isEmptyFile:
                    result.files.append(entry)
                case (".config/pellar", _) where entry.isFile
                    && (entry.name == "config.json" || Self.stagedTarget(entry.name) == "config.json"):
                    Self.add(entry, to: &result, verified: (try? LocalConfiguration.loadIfPresent(
                        environment: [LocalConfiguration.environmentKey: entry.path])) != nil)
                case ("Library/Caches/Pellar", "OfficialAPI") where entry.isDirectory:
                    Self.leaves(entry.path, into: &result, accept: Self.isSpecificationCache)
                case ("Library/Application Support/Pellar", "ReleaseRecords") where entry.isDirectory:
                    Self.classifyRecords(entry.path, into: &result)
                default:
                    result.unrecognized.append(entry.path)
                }
            }
        }
        result.files = result.files.compactMap { entry in
            guard !keys.contains(entry.path), !entry.name.lowercased().hasSuffix(".p8"),
                  let digest = Self.verifiedDigest(entry) else {
                result.unrecognized.append(entry.path)
                return nil
            }
            var verified = entry
            verified.verifiedDigest = digest
            return verified
        }
        for key in keys where result.retainedBuildArtifacts.contains(where: { key == $0 || key.hasPrefix($0 + "/") }) {
            result.unrecognized.append(key)
        }
        result.retainedBuildArtifacts.sort()
        result.files.sort { $0.path < $1.path }
        result.unrecognized = Set(result.unrecognized).sorted()
        return result
    }

    private static func classifyAccess(_ directory: String, config: String, into result: inout UninstallInventory) {
        for app in entries(directory, into: &result) {
            guard app.isDirectory, isDigest(app.name) else { result.unrecognized.append(app.path); continue }
            leaves(app.path, into: &result) { file in
                guard let data = try? read(file.path, max: 8192), let value = try? JSONDecoder().decode(OperationAccess.self, from: data),
                      let identity = try? value.identity.validated(),
                      let hash = try? CanonicalJSON.sha256(of: [config, value.app]),
                      let name = try? CanonicalJSON.sha256(of: JSONValue.object(["operation": .string(value.operation), "identity": identity.json]))
                else { return false }
                return hash == app.name && (stagedTarget(file.name) ?? file.name) == name + ".json"
            }
        }
    }

    private static func isSpecificationCache(_ file: UninstallEntry) -> Bool {
        guard let data = try? read(file.path, max: 16 * 1024 * 1024 + 65) else { return false }
        let name = stagedTarget(file.name) ?? file.name
        return (try? OfficialAPISpecificationSource.verifiesCacheFile(named: name, bytes: data)) == true
    }

    private static func classifyRecords(_ root: String, into result: inout UninstallInventory) {
        let children = entries(root, into: &result)
        // A restored run may leave its original plan behind: verified checkpoints bind both output locations.
        for entry in children where entry.name == "backups" && entry.isDirectory {
            classifyBackups(entry.path, runs: root + "/runs", into: &result)
        }
        for entry in children {
            guard entry.isDirectory else { result.unrecognized.append(entry.path); continue }
            switch entry.name {
            case "artifacts":
                ReleaseRecordArchive.$root.withValue(root) { classifyArtifacts(entry.path, into: &result) }
            case "runs":
                classifyRuns(entry.path, into: &result)
            case "backups":
                break
            case "outputs":
                classifyOutputs(entry.path, into: &result)
            default:
                result.unrecognized.append(entry.path)
            }
        }
    }

    private static func classifyArtifacts(_ directory: String, into result: inout UninstallInventory) {
        for lane in entries(directory, into: &result) {
            guard lane.isDirectory else { result.unrecognized.append(lane.path); continue }
            if lane.name == "reports" {
                classifyReports(lane.path, into: &result)
                continue
            }
            guard let type = ManagedArtifacts.Lane(rawValue: lane.name), type != .release else {
                result.unrecognized.append(lane.path); continue
            }
            for plan in entries(lane.path, into: &result) {
                guard plan.isDirectory else { result.unrecognized.append(plan.path); continue }
                if type == .assetLibrary && plan.name == "preparations" {
                    classifyPreparations(plan.path, into: &result)
                } else if isDigest(plan.name) {
                    let children = entries(plan.path, into: &result)
                    let location = try? ManagedArtifacts.resolve(lane: type, planHash: plan.name)
                    let inspection = location.flatMap { try? ManagedArtifacts.inspect($0) }
                    let status = inspection?["status"]
                    if type == .api, status == "http_succeeded" {
                        guard case .object(let summary)? = inspection?["summary"], summary["businessReadbackPending"] == false else {
                            _ = reportStatus("awaiting_business_readback", path: plan.path, lane: lane.name, action: inspection?["nextAction"], into: &result)
                            continue
                        }
                    }
                    guard reportStatus(status, path: plan.path, lane: lane.name, action: inspection?["nextAction"], into: &result), let location else { continue }
                    for child in children {
                        switch (child.name, child.isFile, child.isDirectory) {
                        case ("plan.json", true, false), ("journal.json", true, false):
                            result.files.append(child)
                        case ("journal.json.lock", true, false):
                            add(child, to: &result, verified: child.isEmptyFile)
                        case ("responses", false, true) where type == .api,
                             ("authorizations", false, true) where type == .api:
                            classifyAPIEvidence(child, location: location, into: &result)
                        default: result.unrecognized.append(child.path)
                        }
                    }
                } else {
                    result.unrecognized.append(plan.path)
                }
            }
        }
    }

    private static func classifyAPIEvidence(_ directory: UninstallEntry, location: ManagedArtifacts.Location,
                                            into result: inout UninstallInventory) {
        guard let builder = try? OfficialAPICatalog.bundled().localRecordBuilder(),
              let plan = try? APIMutationFiles.readPlan(at: URL(fileURLWithPath: location.planPath), builder: builder, localRecordOnly: true),
              let journal = try? APIMutationJournalStore(url: URL(fileURLWithPath: location.journalPath),
                  builder: builder, localRecordOnly: true).load(plan: plan) else {
            result.unrecognized.append(directory.path); return
        }
        leaves(directory.path, into: &result) { file in
            if directory.name == "responses" {
                let suffix = ".response"
                guard file.name.hasSuffix(suffix), isUUID(String(file.name.dropLast(suffix.count))),
                      case .int(let count)? = journal.httpSuccess?.evidence["response_bytes"],
                      count <= 64 * 1024 * 1024, count == file.metadata.st_size,
                      let bytes = try? read(file.path, max: max(count, 1)),
                      journal.httpSuccess?.evidence["response_sha256"] == .string(digest(bytes)) else { return false }
                return true
            }
            let url = URL(fileURLWithPath: file.path)
            guard let authorization = try? APIMutationFiles.readAuthorization(at: url),
                  isUUID(authorization.authorizationID), file.name == authorization.authorizationID + ".authorization.json",
                  let date = ISO8601DateFormatter().date(from: authorization.authorizedAt) else { return false }
            return (try? authorization.validate(plan: plan, runID: journal.runID, at: date)) != nil
        }
    }

    private static func classifyPreparations(_ directory: String, into result: inout UninstallInventory) {
        for role in entries(directory, into: &result) {
            guard role.isDirectory, let type = ManagedArtifacts.AuxiliaryRole(rawValue: role.name) else {
                result.unrecognized.append(role.path); continue
            }
            leaves(role.path, into: &result) { file in
                guard let bytes = try? read(file.path, max: 16 * 1024 * 1024), file.name == digest(bytes) + ".json" else { return false }
                let url = URL(fileURLWithPath: file.path)
                switch type {
                case .reference: return (try? AssetLibraryFiles.readReference(url)) != nil
                case .baseline: return (try? AssetLibraryFiles.readBaseline(url)) != nil
                case .asset: return (try? AssetLibraryFiles.readLibraryAsset(url)) != nil
                case .prepared: return (try? AssetLibraryFiles.readPrepared(url)) != nil
                }
            }
        }
    }

    private static func classifyReports(_ directory: String, into result: inout UninstallInventory) {
        for report in entries(directory, into: &result) {
            guard report.isDirectory, isDigest(report.name) else { result.unrecognized.append(report.path); continue }
            let children = entries(report.path, into: &result)
            let segments = children.first { $0.name == "segments" && $0.isDirectory }
                .map { entries($0.path, into: &result) } ?? []
            guard let verified = try? AnalyticsReportDownloadService.verifiedCompletedFiles(in: URL(fileURLWithPath: report.path))
            else {
                _ = reportStatus(nil, path: report.path, lane: "reports", into: &result)
                continue
            }
            for entry in children where entry.name != "segments" || !entry.isDirectory {
                add(entry, to: &result, verified: entry.isFile && verified.contains(entry.path))
            }
            for entry in segments { add(entry, to: &result, verified: entry.isFile && verified.contains(entry.path)) }
        }
    }

    private static func classifyRuns(_ directory: String, into result: inout UninstallInventory) {
        for run in entries(directory, into: &result) {
            if run.name == ".publication.lock", run.isEmptyFile { result.files.append(run); continue }
            guard run.isDirectory, isUUID(run.name) else { result.unrecognized.append(run.path); continue }
            let files = entries(run.path, into: &result)
            guard let record = releaseRecord(run.path, manifest: "record.json", id: run.name),
                  case .string(let original)? = record.metadata["originalJournalPath"] else {
                _ = reportStatus(nil, path: run.path, lane: "release", into: &result)
                continue
            }
            guard let journal = try? ReleaseJournalStore(url: URL(fileURLWithPath: original)).load(boundTo: record.plan),
                  journal == record.journal else {
                var info = stat()
                if lstat(original, &info) != 0 && errno == ENOENT {
                    _ = reportStatus("original_missing", path: run.path, lane: "release",
                        action: ManagedArtifacts.next(["pellar", "release-records", "restore", "--run-id", run.name]), into: &result)
                } else { _ = reportStatus(nil, path: run.path, lane: "release", into: &result) }
                continue
            }
            guard reportReleaseStatus(record.plan, journal, path: run.path, planPath: run.path + "/" + ReleaseRecordArchive.planFileName,
                                      journalPath: original, into: &result) else { continue }
            recordReleaseFiles(files, manifest: "record.json", locks: ["record.lock"], into: &result)
        }
    }

    private static func classifyBackups(_ directory: String, runs: String, into result: inout UninstallInventory) {
        for backup in entries(directory, into: &result) {
            guard backup.isDirectory, isUUID(backup.name),
                  let active = releaseRecord(runs + "/" + backup.name, manifest: "record.json", id: backup.name),
                  case .string(let original)? = active.metadata["originalJournalPath"] else {
                result.unrecognized.append(backup.path); continue
            }
            _ = reportReleaseStatus(active.plan, active.journal, path: backup.path,
                planPath: runs + "/" + backup.name + "/" + ReleaseRecordArchive.planFileName,
                journalPath: original, into: &result)
            for checkpoint in entries(backup.path, into: &result) {
                guard checkpoint.isDirectory else { result.unrecognized.append(checkpoint.path); continue }
                let files = entries(checkpoint.path, into: &result)
                guard let record = releaseRecord(checkpoint.path, manifest: "manifest.json", id: backup.name),
                      let head = record.journal.events.last,
                      checkpoint.name == "\(head.sequence)-\(head.eventHash)",
                      record.plan == active.plan, active.journal.events.starts(with: record.journal.events) else {
                    result.unrecognized.append(checkpoint.path); continue
                }
                if case .string(let source)? = record.metadata["originalJournalPath"] {
                    result.recordedJournalPaths[source, default: []].insert(runs + "/" + backup.name)
                }
                recordReleaseFiles(files, manifest: "manifest.json", into: &result)
            }
        }
    }

    private static func classifyOutputs(_ directory: String, into result: inout UninstallInventory) {
        for target in entries(directory, into: &result) {
            guard target.isDirectory, !target.name.hasPrefix(".") else { result.unrecognized.append(target.path); continue }
            for output in entries(target.path, into: &result) {
                if target.name == "restored", output.isDirectory, isUUID(output.name) {
                    for copy in entries(output.path, into: &result) { classifyOutput(copy, into: &result) }
                } else { classifyOutput(output, into: &result) }
            }
        }
    }

    private static func classifyOutput(_ output: UninstallEntry, into result: inout UninstallInventory) {
        guard output.isDirectory, isUUID(output.name) else { result.unrecognized.append(output.path); return }
        let files = entries(output.path, into: &result)
        let planPath = output.path + "/" + ReleaseRecordArchive.planFileName
        let original = output.path + "/" + ReleaseRecordArchive.journalFileName
        guard let plan = try? ReleasePlanFile.readPlan(at: URL(fileURLWithPath: planPath)) else {
            result.unrecognized.append(output.path)
            _ = reportStatus(nil, path: output.path, lane: "release", into: &result)
            return
        }
        var journalPath = original, info = stat()
        if lstat(original, &info) != 0 && errno == ENOENT,
           let locations = result.recordedJournalPaths[original], locations.count == 1, let run = locations.first,
           let active = releaseRecord(run, manifest: "record.json", id: (run as NSString).lastPathComponent),
           active.plan == plan, case .string(let path)? = active.metadata["originalJournalPath"] {
            journalPath = path
            if lstat(path, &info) != 0 && errno == ENOENT {
                _ = reportStatus("original_missing", path: output.path, lane: "release",
                    action: ManagedArtifacts.next(["pellar", "release-records", "restore", "--run-id", active.journal.runID]), into: &result)
                return
            }
        }
        guard let journal = try? ReleaseJournalStore(url: URL(fileURLWithPath: journalPath)).load(boundTo: plan) else {
            _ = reportStatus(nil, path: output.path, lane: "release", into: &result)
            return
        }
        guard reportReleaseStatus(plan, journal, path: output.path, planPath: planPath, journalPath: journalPath, into: &result) else { return }
        let locks = [".lock", ".resume.lock"].map { ReleaseRecordArchive.journalFileName + $0 }
        let remaining = files.filter { file in
            if classifyBuildOutput(file, plan: plan, journal: journal, into: &result) { return false }
            guard file.isFile, plan.export.optionsPath == output.path + "/ExportOptions.plist" else { return true }
            switch file.name {
            case "release-draft.json":
                let draft = ReleasePlanDraft(sealed: plan).requiringCrashSymbols(nil)
                let expected = try? CanonicalJSON.data(for: draft)
                add(file, to: &result, verified: expected.map { (try? read(file.path, max: $0.count)) == $0 } == true)
            case "ExportOptions.plist":
                let hash = (try? read(file.path, max: 64 * 1024)).map(digest)
                add(file, to: &result, verified: hash != nil && hash == plan.export.generatedOptionsSHA256)
            default: return true
            }
            return false
        }
        recordReleaseFiles(remaining, locks: locks, into: &result)
    }

    private static func classifyBuildOutput(_ entry: UninstallEntry, plan: ReleasePlan, journal: ReleaseJournal,
                                            into result: inout UninstallInventory) -> Bool {
        let export = (plan.artifact.path as NSString).deletingLastPathComponent
        let archiveParent = (plan.archive.path as NSString).deletingLastPathComponent
        if entry.isDirectory, entry.name == "command-logs", [archiveParent, export].contains((entry.path as NSString).deletingLastPathComponent) {
            leaves(entry.path, into: &result) { log in
                for event in journal.events {
                    let recorded: String?
                    if case .string(let id)? = event.evidence[ReleaseEvidenceKey.attemptID] { recorded = id } else { recorded = nil }
                    guard let attempt = event.attemptID ?? recorded, isUUID(attempt),
                          journal.events.contains(where: { $0.kind == .applyStarted && $0.stepID == event.stepID && $0.attemptID == attempt }),
                          let step = plan.steps.first(where: { $0.id == event.stepID }),
                          (step.kind == .archive && entry.path == archiveParent + "/command-logs") ||
                            (step.kind == .export && entry.path == export + "/command-logs") else { continue }
                    for stream in ["stdout", "stderr"] where log.name == attempt + "-xcodebuild." + stream + ".log" {
                        let prefix = "command_" + stream + "_log_"
                        if event.evidence[prefix + "path"] == .string(log.path),
                           event.evidence[prefix + "bytes"] == .int(Int(log.metadata.st_size)),
                           let hash = verifiedDigest(log), event.evidence[prefix + "sha256"] == .string(hash.map { String(format: "%02x", $0) }.joined()) { return true }
                    }
                }
                return false
            }
            return true
        }
        if entry.isDirectory, entry.path == export, entry.name == "export" {
            let children = entries(entry.path, into: &result)
            let ipa = children.first { $0.path == plan.artifact.path && $0.isFile && $0.name.hasSuffix(".ipa") }
            let keepsIPA = ipa.map { classifyBuildOutput($0, plan: plan, journal: journal, into: &result) } == true
            if let ipa, !keepsIPA { result.unrecognized.append(ipa.path) }
            let companions: Set<String> = ["DistributionSummary.plist", "ExportOptions.plist", "Packaging.log"]
            for child in children where child.path != ipa?.path {
                if keepsIPA, companions.contains(child.name), child.isFile, verifiedDigest(child) != nil {
                    result.retainedBuildArtifacts.append(child.path)
                } else if !classifyBuildOutput(child, plan: plan, journal: journal, into: &result) {
                    result.unrecognized.append(child.path)
                }
            }
            return true
        }
        if entry.isFile, entry.path == plan.artifact.path, entry.name.hasSuffix(".ipa"),
           let fingerprint = journal.artifactFingerprint, fingerprint.path == entry.path,
           let checksum = verifiedDigest(entry),
           checksum.map({ String(format: "%02x", $0) }).joined() == fingerprint.sha256 {
            result.retainedBuildArtifacts.append(entry.path)
            return true
        }
        if entry.isDirectory, entry.path == plan.archive.path, entry.name.hasSuffix(".xcarchive"),
           let archive = plan.steps.first(where: { $0.kind == .archive }),
           let seal = journal.events.last(where: { $0.kind == .stepSucceeded && $0.stepID == archive.id }),
           seal.evidence["archive_path"] == .string(entry.path), let hash = try? ArtifactHashing.sha256Tree(of: URL(fileURLWithPath: entry.path)),
           seal.evidence["archive_sha256"] == .string(hash), retainedArchiveIsSafe(entry.path) {
            result.retainedBuildArtifacts.append(entry.path)
            return true
        }
        if entry.isFile, entry.name.hasSuffix(".json"), let bytes = try? read(entry.path, max: 16 * 1024),
           (try? XcodeReleaseBuildArtifactInspector.verifiesUninstallSidecar(bytes, at: entry.path, plan: plan, journal: journal)) == true {
            result.files.append(entry)
            return true
        }
        return false
    }

    private static func retainedArchiveIsSafe(_ path: String) -> Bool {
        var failed = false
        guard let walker = FileManager.default.enumerator(at: URL(fileURLWithPath: path), includingPropertiesForKeys: nil,
            errorHandler: { _, _ in failed = true; return false }) else { return false }
        for case let url as URL in walker {
            guard let node = entry(at: url.path), node.owned, !node.name.lowercased().hasSuffix(".p8") else { return false }
            if node.isDirectory || node.metadata.st_mode & S_IFMT == S_IFLNK { continue }
            guard node.isFile, verifiedDigest(node) != nil else { return false }
        }
        return !failed
    }

    private static func releaseRecord(_ path: String, manifest: String, id: String)
        -> (metadata: [String: JSONValue], plan: ReleasePlan, journal: ReleaseJournal)?
    {
        guard let index = try? read(path + "/" + manifest, max: 64 * 1024),
              case .object(let metadata)? = try? CanonicalJSON.value(from: index),
              Set(metadata.keys) == ["runID", "planHash", "journalSHA256", "journalHead", "sequence", "appID",
                                     "marketingVersion", "build", "originalJournalPath", "backupDirectory"],
              let plan = try? ReleasePlanFile.readPlan(at: URL(fileURLWithPath: path + "/" + ReleaseRecordArchive.planFileName)),
              let bytes = try? read(path + "/" + ReleaseRecordArchive.journalFileName, max: ReleaseRecordArchive.maximumRecordBytes),
              let journal = try? ReleaseJournalStore.decode(bytes, boundTo: plan), let head = journal.events.last,
              journal.runID == id, metadata["runID"] == .string(id), metadata["planHash"] == .string(plan.planHash),
              metadata["journalHead"] == .string(head.eventHash), metadata["journalSHA256"] == .string(digest(bytes)),
              metadata["sequence"] == .int(head.sequence) else { return nil }
        return (metadata, plan, journal)
    }

    private static func releaseStatus(_ plan: ReleasePlan, _ journal: ReleaseJournal) -> String {
        ReleaseMachineProjection.state(for: plan, journal: journal).status.rawValue
    }

    private static func reportReleaseStatus(_ plan: ReleasePlan, _ journal: ReleaseJournal, path: String, planPath: String, journalPath: String,
                                            into result: inout UninstallInventory) -> Bool {
        if journal.events.last?.kind == .preparationCancelled { return true }
        let status = releaseStatus(plan, journal)
        var info = stat()
        if lstat(journalPath, &info) != 0 && errno == ENOENT {
            return reportStatus("original_missing", path: path, lane: "release",
                action: ManagedArtifacts.next(["pellar", "release-records", "restore", "--run-id", journal.runID]), into: &result)
        }
        let untouched = journal.events.count == 1 && journal.events.first?.kind == .runStarted
        let action = ["pellar", "run", untouched ? "cancel-prepared" : "status", "--plan", planPath, "--journal", journalPath]
            + (untouched ? ["--run-id", journal.runID] : [])
        return reportStatus(.string(status == "cancelled" ? "interrupted" : status), path: path, lane: "release",
                            action: ManagedArtifacts.next(action), into: &result)
    }

    private static func recordReleaseFiles(_ files: [UninstallEntry], manifest: String? = nil, locks: [String] = [],
                                           into result: inout UninstallInventory) {
        for file in files {
            add(file, to: &result, verified: file.isFile && (
                file.name == ReleaseRecordArchive.planFileName || file.name == ReleaseRecordArchive.journalFileName
                || file.name == manifest || (file.isEmptyFile && locks.contains(file.name))))
        }
    }

    @discardableResult
    private static func reportStatus(_ status: JSONValue?, path: String, lane: String, action: JSONValue? = nil,
                                     into result: inout UninstallInventory) -> Bool {
        if case .string(let value)? = status, finished.contains(value) { return true }
        let value: JSONValue
        if case .string(let text)? = status { value = .string(text) } else { value = "unreadable" }
        result.openRuns.append(["lane": .string(lane), "path": .string(path), "status": value,
            "nextAction": action ?? .object(["kind": "blocked", "reason": "Inspect the record at the reported path before cleanup."])])
        return false
    }

    private static func keyReferences(_ environment: [String: String], defaultHome: String) -> Set<String> {
        var configs = environment["ASC_CONFIG_PATH"].map { [$0] } ?? []
        var referenced = ["ASC_PRIVATE_KEY_PATH", "APP_STORE_CONNECT_API_KEY_KEY_FILEPATH"].compactMap { environment[$0] }
        for settings in [environment, ["HOME": defaultHome]] {
            if let local = try? LocalConfiguration.loadIfPresent(environment: settings) {
                referenced += local.configuration.adsProfiles.values.map(\.privateKeyPath)
                for profile in local.configuration.profiles.values {
                    switch profile {
                    case .ascConfig(let path): configs.append(path)
                    case .inline(_, let path, _): referenced.append(path)
                    }
                }
            }
        }
        func expand(_ path: String) -> String { path.hasPrefix("~/") ? defaultHome + String(path.dropFirst()) : path }
        configs = configs.map(expand)
        referenced += configs + configs.compactMap(ASCCredentialsResolver.privateKeyPath(credentialConfig:))
        return Set(referenced.map(expand).compactMap(resolved))
    }

    private static func add(_ entry: UninstallEntry, to result: inout UninstallInventory, verified: Bool) {
        if verified { result.files.append(entry) }
        else { result.unrecognized.append(entry.path) }
    }

    private static func leaves(_ directory: String, into result: inout UninstallInventory, accept: (UninstallEntry) -> Bool) {
        for entry in entries(directory, into: &result) { add(entry, to: &result, verified: entry.isFile && accept(entry)) }
    }

    private static func entries(_ directory: String, into result: inout UninstallInventory) -> [UninstallEntry] {
        guard let directoryEntry = entry(at: directory), directoryEntry.isDirectory, directoryEntry.owned,
              let names = try? FileManager.default.contentsOfDirectory(atPath: directory) else {
            result.unrecognized.append(directory); return []
        }
        result.directories.append(directoryEntry)
        return names.sorted().compactMap { name in
            let path = directory + "/" + name
            guard let entry = entry(at: path), entry.owned else { result.unrecognized.append(path); return nil }
            return entry
        }
    }

    private static func entry(at path: String) -> UninstallEntry? {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        return .init(name: (path as NSString).lastPathComponent, path: path, metadata: info)
    }

    private static func read(_ path: String, max: Int) throws -> Data {
        try SecureLocalFile.readBoundedRegularFile(at: path, maximumBytes: max, subject: "Uninstall inventory")
    }

    private static func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    private static func isDigest(_ name: String) -> Bool {
        name.utf8.count == 64 && name.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
    private static func isUUID(_ name: String) -> Bool { UUID(uuidString: name)?.uuidString.lowercased() == name }

    private static func stagedTarget(_ name: String) -> String? {
        guard name.hasPrefix("."), let dot = name.lastIndex(of: "."), dot != name.startIndex,
              isUUID(String(name[name.index(after: dot)...])) else { return nil }
        return String(name[name.index(after: name.startIndex)..<dot])
    }

    private static func verifiedDigest(_ file: UninstallEntry) -> SHA256.Digest? {
        let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        guard file.isFile, file.owned, fstat(fd, &info) == 0, file.matches(info) else { return nil }
        let checksum = safeDigest(fd, size: info.st_size)
        guard fstat(fd, &info) == 0, file.matches(info) else { return nil }
        return checksum
    }

    private static func safeDigest(_ fd: Int32, size: off_t) -> SHA256.Digest? {
        var hash = SHA256()
        let marker = Data("PRIVATE KEY-----".utf8)
        var bytes = [UInt8](repeating: 0, count: 65_536)
        var suffix = Data(), remaining = size
        while remaining > 0 {
            let count = bytes.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress!, min(Int(remaining), $0.count)) }
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { return nil }
            remaining -= off_t(count)
            let chunk = Data(bytes.prefix(count))
            hash.update(data: chunk)
            suffix.append(chunk)
            guard suffix.range(of: marker) == nil else { return nil }
            suffix = Data(suffix.suffix(marker.count - 1))
        }
        return hash.finalize()
    }

    func remove(_ inventory: UninstallInventory) throws {
        // Recheck the entire inventory before the first unlink, then verify each
        // entry again relative to its opened parent. Directories only go if empty.
        let directories = Dictionary(inventory.directories.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
        var directoryIDs: Set<[UInt64]> = []
        for directory in inventory.directories {
            let identity = [UInt64(bitPattern: Int64(directory.metadata.st_dev)), directory.metadata.st_ino]
            guard directoryIDs.insert(identity).inserted else { throw Self.changed(directory.path) }
        }
        var locks: [Int32] = []
        defer { for fd in locks { close(fd) } }
        for file in inventory.files where file.isLock {
            var descriptor: Int32 = -1
            try Self.withParent(of: file, directories: directories) { fd in
                descriptor = openat(fd, file.name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
                guard descriptor >= 0 else { throw Self.changed(file.path) }
            }
            locks.append(descriptor)
            var info = stat()
            guard fstat(descriptor, &info) == 0, file.matches(info), flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
                throw Self.changed(file.path)
            }
        }
        for entry in inventory.files + inventory.directories {
            guard Self.resolved(entry.path) == entry.path,
                  let current = Self.entry(at: entry.path), entry.matches(current.metadata) else { throw Self.changed(entry.path) }
        }
        for entry in inventory.files.filter({ !$0.isLock }) + inventory.files.filter(\.isLock) {
            try Self.withParent(of: entry, directories: directories) { parent in
                try Self.removeVerified(entry, parent: parent)
            }
        }
        for directory in directories.values.sorted(by: { $0.path.count > $1.path.count }) {
            if inventory.retainedCredentialDirectories.contains(where: { $0 == directory.path || $0.hasPrefix(directory.path + "/") }) { continue }
            if inventory.retainedBuildArtifacts.contains(where: { $0.hasPrefix(directory.path + "/") }) { continue }
            try Self.withParent(of: directory, directories: directories) { parent in
                var info = stat()
                guard fstatat(parent, directory.name, &info, AT_SYMLINK_NOFOLLOW) == 0, directory.identityMatches(info),
                      unlinkat(parent, directory.name, AT_REMOVEDIR) == 0 else { throw Self.changed(directory.path) }
            }
        }
    }

    /// Capture the directory entry before unlinking so that an editor writing to its
    /// original name cannot substitute a different object after the last check.
    private static func removeVerified(_ entry: UninstallEntry, parent: Int32) throws {
        let original = openat(parent, entry.name, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
        guard original >= 0 else { throw changed(entry.path) }
        defer { close(original) }
        var info = stat()
        guard let digest = entry.verifiedDigest, fstat(original, &info) == 0, entry.matches(info) else { throw changed(entry.path) }

        let holding = ".pellar-uninstall-" + UUID().uuidString.lowercased()
        guard mkdirat(parent, holding, 0o700) == 0 else { throw changed(entry.path) }
        defer { _ = unlinkat(parent, holding, AT_REMOVEDIR) }
        let captured = openat(parent, holding, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard captured >= 0 else { throw changed(entry.path) }
        defer { close(captured) }
        guard renameatx_np(parent, entry.name, captured, entry.name, UInt32(RENAME_EXCL)) == 0 else { throw changed(entry.path) }
        if fstatat(captured, entry.name, &info, AT_SYMLINK_NOFOLLOW) == 0,
           entry.matchesAfterRename(info), safeDigest(original, size: info.st_size) == digest,
           fstat(original, &info) == 0, entry.matchesAfterRename(info),
           unlinkat(captured, entry.name, 0) == 0 { return }

        // Never replace a new file at the original name while restoring a mismatch.
        if renameatx_np(captured, entry.name, parent, entry.name, UInt32(RENAME_EXCL)) == 0 { throw changed(entry.path) }
        let recovery = ((entry.path as NSString).deletingLastPathComponent as NSString).appendingPathComponent(holding + "/" + entry.name)
        throw OpsError(code: .configurationError, message: "Uninstall stopped. The retained item is at " + recovery + ". Inspect it and the original path before retrying.")
    }

    private static func withParent(of entry: UninstallEntry, directories: [String: UninstallEntry],
                                   body: (Int32) throws -> Void) throws {
        let parent = (entry.path as NSString).deletingLastPathComponent
        let fd = open(parent, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw changed(parent) }
        defer { close(fd) }
        var info = stat()
        guard resolved(parent) == parent, fstat(fd, &info) == 0,
              directories[parent]?.identityMatches(info) != false else { throw changed(parent) }
        try body(fd)
    }

    private static func changed(_ path: String) -> OpsError {
        .init(code: .configurationError, message: "Uninstall stopped at \(path). Inspect the path and rerun the preview.")
    }

    fileprivate static func resolved(_ path: String) -> String? {
        guard let pointer = realpath(path, nil) else { return nil }
        defer { free(pointer) }
        return String(cString: pointer)
    }

    /// True for a directory the current user owns, false when absent. With
    /// `allowLink`, a user-owned symlink to such a directory also counts.
    private static func owned(_ path: String, allowLink: Bool) throws -> Bool {
        var info = stat()
        let status = lstat(path, &info)
        if status != 0, errno == ENOENT { return false }
        if status == 0, info.st_uid == geteuid() {
            if info.st_mode & S_IFMT == S_IFDIR { return true }
            var target = stat()
            if allowLink, info.st_mode & S_IFMT == S_IFLNK, stat(path, &target) == 0,
               target.st_mode & S_IFMT == S_IFDIR, target.st_uid == geteuid() { return true }
        }
        throw OpsError(code: .configurationError,
            message: "Uninstall requires a current-user-owned directory at \(path); Pellar's own directories may not be symlinks.")
    }
}
