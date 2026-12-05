import ArgumentParser
import Foundation
import PellarCore

public struct ReleaseRecordsCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "release-records",
        abstract: "Find durable release records and restore exact backed-up history.",
        subcommands: [ReleaseRecordsListCommand.self, ReleaseRecordsRestoreCommand.self])
    @OptionGroup public var global: GlobalOptions
    public init() {}
}

public struct ReleaseRecordsListCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "list", abstract: "List durable run identities and backup locations without contacting Apple.")
    @OptionGroup public var global: GlobalOptions
    @Option(name: .customLong("app"), help: "Filter records by exact ASC app ID.") var app: String?
    public init() {}
    public func run() throws {
        let records = try ManagedArtifacts.records(lane: .release).filter { row in
            guard let app else { return true }
            if case .object(let summary)? = row["summary"] { return summary["appID"] == .string(app) }
            return false
        }
        ASCCommandSupport.emit(subcommand: "release-records list", data: ["items": .array(records.map(JSONValue.object))],
            human: try records.map { fields in String(decoding: try CanonicalJSON.data(for: JSONValue.object(fields)), as: UTF8.self) })
    }
}

public struct ReleaseRecordsRestoreCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "restore", abstract: "Restore an absent run from checksum-verified immutable checkpoints; never mint history or authority.")
    @OptionGroup public var global: GlobalOptions
    @Option(name: .customLong("run-id"), help: "Canonical run UUID from release-records list.") var runID: String
    @Option(name: .customLong("output-directory"), help: "Optional new private restore destination; otherwise allocate one in durable release storage.") var output: String?
    public init() {}
    public func run() throws {
        guard UUID(uuidString: runID)?.uuidString.lowercased() == runID else { throw OpsError(code: .usageError, message: "Select a canonical release run UUID.") }
        guard let output = self.output.map(ReleaseRecordArchive.resolvedLocation)
                ?? ReleaseRecordArchive.root.map({ $0 + "/outputs/restored/" + runID + "/" + UUID().uuidString.lowercased() }) else {
            throw OpsError(code: .configurationError, message: "The durable release-record directory is unavailable.")
        }
        try PrivateReleaseOutputPolicy.requireOutsideGitCheckout(output)
        let (plan, journal) = try ReleaseRecordArchive.restore(runID: runID, output: output)
        let location = ManagedArtifacts.Location(lane: .release, planHash: plan.planHash,
            planPath: output + "/" + ReleaseRecordArchive.planFileName, journalPath: output + "/" + ReleaseRecordArchive.journalFileName, runID: journal.runID)
        ASCCommandSupport.emit(subcommand: "release-records restore", data: [
            "runID": .string(journal.runID), "planHash": .string(plan.planHash),
            "artifacts": location.json,
            "nextAction": ManagedArtifacts.next(ManagedArtifacts.command(lane: .release, group: "run", verb: "reconcile", location: location)),
            "authorizationRestored": .bool(false), "remoteWrites": .bool(false),
        ], human: ["Restored exact plan and journal for \(journal.runID) to \(output).", "Reconcile before resuming; release authorization was not restored."])
    }
}
