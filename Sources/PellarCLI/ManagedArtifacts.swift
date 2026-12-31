import ArgumentParser
import CryptoKit
import Darwin
import Foundation
import PellarASC
import PellarCore
import PellarExecution

/// Locates artifacts; the lane's typed plan and journal remain the authority.
enum ManagedArtifacts {
    enum Lane: String, CaseIterable, Sendable {
        case api, productPages = "product-pages", assetLibrary = "asset-library", release
    }
    enum AuxiliaryRole: String { case reference, baseline, asset, prepared }
    struct Location: Sendable {
        let lane: Lane
        let planHash: String
        let planPath: String
        let journalPath: String
        var runID: String? = nil
        var outputPath: String? = nil
        var context: [String] = []
        var json: JSONValue {
            var value: [String: JSONValue] = ["lane": .string(lane.rawValue), "planHash": .string(planHash),
                "planPath": .string(planPath), "journalPath": .string(journalPath)]
            if let runID { value["runID"] = .string(runID) }
            if let outputPath { value["outputPath"] = .string(outputPath) }
            if !context.isEmpty { value["context"] = .array(context.map(JSONValue.string)) }
            return .object(value)
        }
    }
    @TaskLocal static var inputData: (@Sendable (Int) throws -> Data)?

    static func publishPlan<T: Encodable>(_ plan: T, lane: Lane, planHash: String,
                                          output: String? = nil, context: [String] = []) throws -> Location {
        guard lane != .release else { throw failure("Release plans use the existing release-record archive.") }
        try requireHash(planHash)
        let bytes = try CanonicalJSON.data(for: plan)
        let actual = try staged(bytes) { try readHash(lane: lane, path: $0.path) }
        guard actual == planHash else { throw failure("Plan hash and typed artifact disagree.") }
        let path = try output ?? root() + "/artifacts/" + lane.rawValue + "/" + planHash + "/plan.json"
        try publish(bytes, at: path, managed: output == nil)
        return Location(lane: lane, planHash: planHash, planPath: path,
                        journalPath: URL(fileURLWithPath: path).deletingLastPathComponent().appendingPathComponent("journal.json").path,
                        context: context)
    }

    static func resolve(lane: Lane, planPath: String? = nil, journalPath: String? = nil,
                        planHash: String? = nil, runID: String? = nil) throws -> Location {
        let selectors = [planPath != nil, planHash != nil, runID != nil].filter { $0 }.count
        guard selectors == 1, journalPath == nil || planPath != nil else {
            throw OpsError(code: .usageError, message: "Select exactly one --plan, --plan-hash or --run-id; --journal belongs to explicit --plan only.")
        }
        if let runID {
            guard UUID(uuidString: runID)?.uuidString.lowercased() == runID else { throw failure("Select a canonical run UUID.") }
            if lane == .release { return try releaseLocation(runID) }
            let matches = try locations(lane).filter { $0.runID == runID }
            guard matches.count == 1 else { throw failure("The exact run is missing or has multiple journals; no run was selected.") }
            return matches[0]
        }
        let path: String
        if let planPath { path = planPath }
        else {
            guard lane != .release, let planHash else { throw failure("Release records require an exact run ID.") }
            try requireHash(planHash)
            let directory = try root() + "/artifacts/" + lane.rawValue + "/" + planHash
            guard try exists(directory) else { throw failure("The selected managed plan does not exist.") }
            try ReleaseRecordArchive.directory(directory)
            path = directory + "/plan.json"
        }
        try requirePath(path)
        let actual = try readHash(lane: lane, path: path)
        if let planHash, actual != planHash { throw failure("Managed directory and sealed plan hash disagree.") }
        var location = Location(lane: lane, planHash: actual, planPath: path,
            journalPath: journalPath ?? URL(fileURLWithPath: path).deletingLastPathComponent().appendingPathComponent("journal.json").path)
        try requirePath(location.journalPath)
        if try exists(location.journalPath) { location.runID = try runIdentity(location) }
        return location
    }

    static func responsePath(_ path: String) throws -> String {
        try requirePath(path)
        guard try !exists(path) else { throw failure("Response destination already exists; it will not be overwritten.") }
        try prepareParent(path, managed: false)
        return path
    }

    static func saveAuxiliary<T: Encodable>(_ value: T, role: AuxiliaryRole, output: String? = nil) throws -> String {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("pellar-auxiliary-" + UUID().uuidString.lowercased())
        let staged = directory.appendingPathComponent("input.json")
        defer { try? FileManager.default.removeItem(at: directory) }
        try AssetLibraryFiles.write(value, to: staged)
        let bytes = try SecureLocalFile.readBoundedRegularFile(at: staged.path, maximumBytes: 16 * 1024 * 1024,
            requiresPrivateOwnership: true, subject: "Prepared artifact")
        let path = try output ?? root() + "/artifacts/asset-library/preparations/" + role.rawValue + "/" + digest(bytes) + ".json"
        try publish(bytes, at: path, managed: output == nil)
        return path
    }

    static func reportDirectory(identity: APICredentialIdentity, request: String, report: String, instance: String,
                                output: String? = nil) throws -> String {
        if let output { try requirePath(output); return output }
        _ = try identity.validated()
        guard [request, report, instance].allSatisfy({ !$0.isEmpty && !$0.contains("\0") }) else { throw failure("Select the exact nonempty report chain.") }
        let selection: JSONValue = .object(["identity": identity.json, "request": .string(request),
            "report": .string(report), "instance": .string(instance)])
        let path = try root() + "/artifacts/reports/" + CanonicalJSON.sha256(of: selection)
        try ReleaseRecordArchive.directory(path)
        return path
    }

    static func withInputFile<T>(_ path: String, maximumBytes: Int = 16 * 1024 * 1024,
                                 read: (URL) throws -> T) throws -> T {
        if path != "-" { return try read(URL(fileURLWithPath: path)) }
        let bytes: Data
        if let inputData { bytes = try inputData(maximumBytes) }
        else {
            guard isatty(STDIN_FILENO) == 0 else { throw OpsError(code: .usageError, message: "--input - requires bounded non-terminal standard input.") }
            var data = Data()
            while data.count <= maximumBytes {
                guard let chunk = try FileHandle.standardInput.read(upToCount: min(65_536, maximumBytes + 1 - data.count)), !chunk.isEmpty else { break }
                data.append(chunk)
            }
            bytes = data
        }
        guard !bytes.isEmpty, bytes.count <= maximumBytes else { throw OpsError(code: .usageError, message: "Structured standard input is empty or exceeds the artifact size limit.") }
        return try staged(bytes, read: read)
    }

    static func credentialArguments(_ credentials: ASCCredentialOptions) -> [String] {
        var argv: [String] = []
        for (flag, value) in [("--profile", credentials.profile), ("--key-kind", credentials.keyKind),
                              ("--issuer-id", credentials.issuerId), ("--key-id", credentials.keyId), ("--private-key", credentials.privateKey)] {
            if let value { argv += [flag, value] }
        }
        return argv
    }

    static func contextArguments(credentials: ASCCredentialOptions, project: String? = nil, registryDirectory: String? = nil) -> [String] {
        credentialArguments(credentials) + (project.map { ["--project", $0] } ?? [])
            + (registryDirectory.map { ["--registry-directory", $0] } ?? [])
    }

    /// The only exit from a 429 closure without a usable deadline: cancel the run, then prepare a new plan.
    static func rateLimitExit(_ location: Location, context: [String] = []) -> JSONValue {
        let cancel = command(lane: location.lane, group: "run", verb: "cancel", location: location, context: context)
        return .object(["kind": "blocked", "reason": .string(ZeroWriteClosure.missingDeadline.message),
                        "action": ZeroWriteClosure.inspectionAction, "command": .array(cancel.map(JSONValue.string))])
    }
    /// `error` with that exit in place of the bare `inspect_rate_limit` next action.
    static func withRateLimitExit(_ error: Error, location: Location, context: [String] = []) -> Error {
        guard let ops = error as? OpsError, ops.details?["nextAction"] == ZeroWriteClosure.inspectionAction else { return error }
        var details = ops.details ?? [:]
        details["nextAction"] = rateLimitExit(location, context: context)
        return OpsError(code: ops.code, message: ops.message, details: details)
    }
    static func next(_ command: [String]) -> JSONValue { .object(["kind": "run", "command": .array(command.map(JSONValue.string))]) }

    static func command(lane: Lane, group: String, verb: String, location: Location, context: [String] = []) -> [String] {
        let context = context.isEmpty ? location.context : context
        let prefix = lane == .release ? ["pellar", "run", verb] : ["pellar", lane.rawValue, group, verb]
        if lane == .release { return prefix + ["--plan", location.planPath, "--journal", location.journalPath] + context }
        let managedSuffix = "/artifacts/" + lane.rawValue + "/" + location.planHash + "/plan.json"
        if let root = ReleaseRecordArchive.root, location.planPath == root + managedSuffix {
            if let runID = location.runID, group == "run" || verb == "authorization-template" {
                return prefix + ["--run-id", runID] + context
            }
            return prefix + ["--plan-hash", location.planHash] + context
        }
        return prefix + ["--plan", location.planPath] + ((group == "run" || verb == "authorization-template" || location.runID != nil) ? ["--journal", location.journalPath] : []) + context
    }

    static func hasAPIRecords() throws -> Bool {
        guard let root = ReleaseRecordArchive.root else { return false }
        let directory = root + "/artifacts/api"
        guard try exists(directory) else { return false }
        try ReleaseRecordArchive.directory(directory)
        return try FileManager.default.contentsOfDirectory(atPath: directory).contains { !$0.hasPrefix(".") }
    }

    static func records(lane: Lane? = nil, includeAPI: Bool = true) throws -> [[String: JSONValue]] {
        var result: [[String: JSONValue]] = []
        for selected in lane.map({ [$0] }) ?? Lane.allCases where includeAPI || selected != .api {
            if selected == .release {
                for metadata in try ReleaseRecordArchive.records() {
                    guard case .string(let runID)? = metadata["runID"] else { throw failure("Release record is missing its run identity.") }
                    if metadata["status"] == "incomplete" {
                        // Restore needs the run index to prove no other journal is active, so it is not offered here.
                        result.append(["lane": "release", "runID": .string(runID), "status": "incomplete_record",
                            "reason": metadata["reason"] ?? .null, "runDirectory": metadata["runDirectory"] ?? .null,
                            "hasBackup": metadata["hasBackup"] ?? false,
                            "nextAction": .object(["kind": "blocked", "reason": .string(metadata["hasBackup"] == true
                                ? "The run index is missing, so restore cannot prove no other journal is active. Resume the run from its original journal if it still exists; otherwise ask the owner to inspect the checkpoints under backups/ and repair the index manually."
                                : "The run directory has no index and no backup checkpoint; it holds no recoverable history. Ask the owner before removing it.")])])
                        continue
                    }
                    do { result.append(try inspect(releaseLocation(runID, metadata: metadata))) }
                    catch let error as OpsError where error.details?["originalMissing"] == true {
                        let archived = try ReleasePlanFile.readPlan(at: URL(fileURLWithPath: root() + "/runs/" + runID + "/" + ReleaseRecordArchive.planFileName))
                        guard metadata["planHash"] == .string(archived.planHash) else { throw failure("The release record and archived plan disagree.") }
                        result.append(["lane": "release", "runID": .string(runID), "status": "original_missing",
                            "summary": .object(["appID": .string(archived.app.id), "marketingVersion": .string(archived.release.marketingVersion), "build": .string(archived.release.build)]),
                            "nextAction": next(["pellar", "release-records", "restore", "--run-id", runID])])
                    }
                }
            } else {
                for location in try locations(selected) { result.append(try inspect(location)) }
            }
        }
        return result
    }

    static func inspect(_ input: Location, trialReceipt: DefaultTrialReceipt? = nil) throws -> [String: JSONValue] {
        var location = input
        var summary: [String: JSONValue] = [:]
        var status = "prepared"
        var nextAction = next(command(lane: location.lane, group: "run", verb: "start", location: location))
        var continuations: [String: JSONValue] = ["show": .array(command(lane: location.lane, group: "plan", verb: "show", location: location).map(JSONValue.string))]
        if try exists(location.journalPath) {
            location.runID = try runIdentity(location)
            continuations["status"] = .array(command(lane: location.lane, group: "run", verb: "status", location: location).map(JSONValue.string))
        }
        switch location.lane {
        case .api:
            let builder = try OfficialAPICatalog.bundled().localRecordBuilder()
            let plan = try APIMutationFiles.readPlan(at: URL(fileURLWithPath: location.planPath), builder: builder, localRecordOnly: true)
            summary = ["operationID": .string(plan.draft.input.operationID), "identity": plan.draft.account.json]
            if location.runID != nil {
                let journal = try APIMutationJournalStore(url: URL(fileURLWithPath: location.journalPath), builder: builder, localRecordOnly: true).load(plan: plan)
                status = journal.status
                summary["businessReadbackPending"] = .bool(status == "http_succeeded" && plan.verifiedReadbackState != nil && !journal.businessReadbackVerified)
                if status == "awaiting_authorization" { nextAction = next(command(lane: .api, group: "plan", verb: "authorization-template", location: location)) }
                else if journal.businessReadbackVerified { nextAction = .null }
                else if status == "http_rejected" {
                    summary["httpStatus"] = journal.events.last?.evidence["http_status"]
                    nextAction = .object(["kind": "blocked", "reason": "App Store Connect refused this dispatch. Review the error and use a separately authorized run for another dispatch."])
                }
                else if journal.intent != nil, case .ppoPromotion? = plan.draft.policyContext {
                    var argv = ["pellar", "ppo-promotions", "status", "--plan", location.planPath, "--journal", location.journalPath]
                    var index = 0
                    while index + 1 < location.context.count {
                        if location.context[index] != "--project" { argv += Array(location.context[index...index + 1]) }
                        index += 2
                    }
                    nextAction = networkContinuation(argv, location: location, identity: plan.draft.account,
                        project: plan.draft.policyContext?.projectID ?? plan.draft.routingProject, operation: plan.draft.input.operationID)
                } else if journal.intent != nil, let reason = OfficialMutationObservation.resourceLimitation(plan, createdID: journal.createdResourceID) {
                    nextAction = ["kind": "blocked", "reason": .string(reason)]
                } else if journal.intent != nil, let readback = plan.draft.readback, !plan.supportsAPIObservation {
                    nextAction = ["kind": "blocked", "reason": .string(readback.guidance + " Reconcile the original request. Do not resend.")]
                } else if journal.intent != nil, plan.draft.readback == nil, let reason = OfficialMutationObservation.manualVerification(plan.draft.input, createdID: journal.createdResourceID) {
                    nextAction = ["kind": "blocked", "reason": .string(reason)]
                } else if journal.intent != nil && plan.supportsAPIObservation {
                    var argv = command(lane: .api, group: "run", verb: "observe", location: location)
                    let trial = DefaultTrialReceipt.required(for: plan.draft.input)
                    if trial && (trialReceipt?.planHash != plan.planHash || location.outputPath == nil) {
                        let reason = location.outputPath == nil
                            ? "Use api run observe --response with this run's original private 201. If unavailable, reconcile manually. Do not resend."
                            : DefaultTrialReceipt.unverifiable
                        nextAction = ["kind": "blocked", "reason": .string(reason)]
                    } else {
                        if trial, let path = location.outputPath { argv += ["--response", path] }
                        nextAction = networkContinuation(argv, location: location, identity: plan.draft.account,
                            project: plan.draft.policyContext?.projectID ?? plan.draft.routingProject, operation: plan.draft.input.operationID)
                    }
                } else { nextAction = .object(["kind": "blocked", "reason": "Inspect this exact dispatched or ended API run; its intent must not be replayed."]) }
            }
        case .productPages:
            let plan = try ProductPageFiles.readPlan(URL(fileURLWithPath: location.planPath))
            summary = ["appID": .string(plan.draft.appID)]
            let review = plan.draft.operations.first?.productReview?.snapshot
            let screenshot = plan.draft.operations.first?.reviewScreenshot
            let nativeReview = review != nil || screenshot != nil
            if nativeReview {
                nextAction = next(productReviewCommand(stage: "start", location: location))
                if location.runID != nil {
                    continuations["status"] = .array(productReviewCommand(stage: "status", location: location).map(JSONValue.string))
                }
            }
            if location.runID != nil {
                let journal = try ProductPageJournalStore(url: URL(fileURLWithPath: location.journalPath)).load(plan: plan)
                status = journal.status(plan: plan)
                if status == OpsErrorCode.rateLimited.rawValue { nextAction = rateLimitExit(location) }
                else if journal.hasUnresolvedWrite(plan: plan) {
                    if nativeReview, let identity = review?.identity ?? screenshot?.identity {
                        nextAction = networkContinuation(productReviewCommand(stage: "reconcile", location: location), location: location,
                            identity: identity, project: review?.projectID, operation: nil)
                    } else { nextAction = next(command(lane: .productPages, group: "run", verb: "reconcile", location: location)) }
                } else if let pending = journal.pending(plan: plan), !journal.finished, !journal.cancelled {
                    nextAction = next(command(lane: .productPages, group: "plan", verb: "authorization-template", location: location) + ["--action", pending.action.rawValue])
                } else if nativeReview, journal.finished, let identity = review?.identity ?? screenshot?.identity {
                    var selector = location
                    selector.context = []
                    let argv = ["pellar", "product-review", "status"]
                        + Array(command(lane: .productPages, group: "run", verb: "status", location: selector).dropFirst(4)) + location.context
                    nextAction = networkContinuation(argv, location: location, identity: identity, project: review?.projectID, operation: nil)
                } else { nextAction = .null }
            }
        case .assetLibrary:
            let plan = try AssetLibraryFiles.readPlan(URL(fileURLWithPath: location.planPath))
            summary = ["appID": .string(plan.draft.appID), "libraryID": .string(plan.draft.libraryID)]
            if location.runID != nil {
                let journal = try AssetLibraryJournalStore(url: URL(fileURLWithPath: location.journalPath)).load(plan: plan)
                status = journal.status(plan: plan)
                if status == OpsErrorCode.rateLimited.rawValue { nextAction = rateLimitExit(location) }
                else if journal.hasUnresolvedWrite(plan: plan) { nextAction = next(command(lane: .assetLibrary, group: "run", verb: "reconcile", location: location)) }
                else if let pending = journal.pending(plan: plan), !journal.finished, !journal.cancelled {
                    nextAction = next(command(lane: .assetLibrary, group: "plan", verb: "authorization-template", location: location) + ["--action", pending.action.rawValue])
                } else { nextAction = .null }
            }
        case .release:
            let plan = try ReleasePlanFile.readPlan(at: URL(fileURLWithPath: location.planPath))
            let journal = try ReleaseJournalStore(url: URL(fileURLWithPath: location.journalPath)).load(boundTo: plan)
            let state = ReleaseMachineProjection.state(for: plan, journal: journal)
            status = try CanonicalJSON.object(from: state)["status"].flatMap { if case .string(let value) = $0 { value } else { nil } } ?? "recorded"
            summary = ["appID": .string(plan.app.id), "marketingVersion": .string(plan.release.marketingVersion), "build": .string(plan.release.build)]
            nextAction = next(command(lane: .release, group: "run", verb: "reconcile", location: location))
            continuations["show"] = .array(command(lane: .release, group: "run", verb: "status", location: location).map(JSONValue.string))
        }
        return ["artifacts": location.json, "status": .string(status), "summary": .object(summary),
                "nextAction": nextAction, "continuations": .object(continuations), "remoteWrites": false]
    }

    private static func productReviewCommand(stage: String, location: Location) -> [String] {
        var selector = location
        selector.context = []
        return ["pellar", "product-review", "run", "--stage", stage]
            + Array(command(lane: .productPages, group: "run", verb: "status", location: selector).dropFirst(4)) + location.context
    }

    static func networkContinuation(_ argv: [String], location: Location, identity expected: APICredentialIdentity,
                                    project sealedProject: String?, operation: String?) -> JSONValue {
        guard var credentials = try? ASCCredentialOptions.parse([]) else {
            return .object(["kind": "blocked", "reason": "Credential context could not be initialized; no identity was selected.",
                "command": .array(argv.map(JSONValue.string))])
        }
        var project = sealedProject
        var index = 0
        var valid = location.context.count.isMultiple(of: 2)
        while index + 1 < location.context.count {
            let value = location.context[index + 1]
            switch location.context[index] {
            case "--profile": credentials.profile = value
            case "--key-kind": credentials.keyKind = value
            case "--issuer-id": credentials.issuerId = value
            case "--key-id": credentials.keyId = value
            case "--private-key": credentials.privateKey = value
            case "--project": project = value
            case "--registry-directory": break
            default: valid = false
            }
            index += 2
        }
        let identity = try? ASCCredentialsResolver.identity(flags: credentials.flags(project: project,
            capability: operation.flatMap { KeyCapability(rawValue: $0) }))
        guard valid, identity == expected else {
            return .object(["kind": "blocked", "reason": "Select the original sealed credential context before this exact read-back; no alternative identity was probed.",
                "command": .array(argv.map(JSONValue.string))])
        }
        return next(argv)
    }

    private static func root() throws -> String {
        guard let root = ReleaseRecordArchive.root else { throw failure("The per-user artifact root is unavailable.") }
        try requirePath(root)
        return root
    }
    /// Inspects API records one at a time so one unreadable record cannot hide the others.
    static func apiRecords() throws -> (items: [[String: JSONValue]], errors: [(planHash: String, error: OpsError)]) {
        let directory = try root() + "/artifacts/" + Lane.api.rawValue
        guard try exists(directory) else { return ([], []) }
        try ReleaseRecordArchive.directory(directory)
        var items: [[String: JSONValue]] = [], errors: [(planHash: String, error: OpsError)] = []
        for hash in try FileManager.default.contentsOfDirectory(atPath: directory).sorted() where hash != "preparations" && !hash.hasPrefix(".") {
            do {
                try requireHash(hash)
                items.append(try inspect(resolve(lane: .api, planHash: hash)))
            } catch let error as OpsError { errors.append((hash, error)) }
        }
        return (items, errors)
    }
    static func locations(_ lane: Lane) throws -> [Location] {
        let directory = try root() + "/artifacts/" + lane.rawValue
        guard try exists(directory) else { return [] }
        try ReleaseRecordArchive.directory(directory)
        return try FileManager.default.contentsOfDirectory(atPath: directory).sorted().filter { $0 != "preparations" && !$0.hasPrefix(".") }.map { hash in
            try naming(directory + "/" + hash) {
                try requireHash(hash)
                return try resolve(lane: lane, planHash: hash)
            }
        }
    }
    /// Keeps the original error and adds `unreadableRunDirectory`, so a scan
    /// that fails closed says which run stopped it.
    static func naming<T>(_ runDirectory: String, _ body: () throws -> T) throws -> T {
        do { return try body() } catch {
            var mapped = (error as? OpsError) ?? OpsError(code: .configurationError, message: String(describing: error))
            if mapped.details?["unreadableRunDirectory"] == nil {
                mapped.details = (mapped.details ?? [:]).merging(["unreadableRunDirectory": .string(runDirectory)]) { _, new in new }
            }
            throw mapped
        }
    }
    private static func readHash(lane: Lane, path: String) throws -> String {
        switch lane {
        case .api: try APIMutationFiles.readPlan(at: URL(fileURLWithPath: path), builder: OfficialAPICatalog.bundled().localRecordBuilder(), localRecordOnly: true).planHash
        case .productPages: try ProductPageFiles.readPlan(URL(fileURLWithPath: path)).planHash
        case .assetLibrary: try AssetLibraryFiles.readPlan(URL(fileURLWithPath: path)).planHash
        case .release: try ReleasePlanFile.readPlan(at: URL(fileURLWithPath: path)).planHash
        }
    }
    private static func runIdentity(_ location: Location) throws -> String {
        switch location.lane {
        case .api:
            let builder = try OfficialAPICatalog.bundled().localRecordBuilder()
            let plan = try APIMutationFiles.readPlan(at: URL(fileURLWithPath: location.planPath), builder: builder, localRecordOnly: true)
            return try APIMutationJournalStore(url: URL(fileURLWithPath: location.journalPath), builder: builder, localRecordOnly: true).load(plan: plan).runID
        case .productPages:
            let plan = try ProductPageFiles.readPlan(URL(fileURLWithPath: location.planPath))
            return try ProductPageJournalStore(url: URL(fileURLWithPath: location.journalPath)).load(plan: plan).runID
        case .assetLibrary:
            let plan = try AssetLibraryFiles.readPlan(URL(fileURLWithPath: location.planPath))
            return try AssetLibraryJournalStore(url: URL(fileURLWithPath: location.journalPath)).load(plan: plan).runID
        case .release:
            let plan = try ReleasePlanFile.readPlan(at: URL(fileURLWithPath: location.planPath))
            return try ReleaseJournalStore(url: URL(fileURLWithPath: location.journalPath)).load(boundTo: plan).runID
        }
    }
    private static func releaseLocation(_ id: String, metadata: [String: JSONValue]? = nil) throws -> Location {
        let records = try metadata.map { [$0] } ?? ReleaseRecordArchive.records().filter { $0["runID"] == .string(id) }
        guard records.count == 1, case .string(let journalPath)? = records[0]["originalJournalPath"],
              case .string(let hash)? = records[0]["planHash"] else { throw failure("The exact release record is missing or ambiguous.") }
        try requireHash(hash)
        try requirePath(journalPath)
        guard try exists(journalPath) else {
            throw OpsError(code: .configurationError, message: "The original release journal is absent; restore this exact run before resuming.",
                details: ["originalMissing": true, "nextAction": next(["pellar", "release-records", "restore", "--run-id", id])])
        }
        let planPath = try root() + "/runs/" + id + "/" + ReleaseRecordArchive.planFileName
        let location = Location(lane: .release, planHash: hash, planPath: planPath, journalPath: journalPath, runID: id)
        guard try readHash(lane: .release, path: planPath) == hash, try runIdentity(location) == id else { throw failure("The release record, original journal and sealed plan disagree.") }
        return location
    }
    private static func publish(_ bytes: Data, at path: String, managed: Bool) throws {
        try requirePath(path)
        guard bytes.count <= 16 * 1024 * 1024 else { throw failure("The artifact exceeds its size limit.") }
        try prepareParent(path, managed: managed)
        if let current = try SecureLocalFile.readBoundedRegularFileIfPresent(at: path, maximumBytes: 16 * 1024 * 1024,
            requiresPrivateOwnership: true, subject: "Managed artifact") {
            guard current == bytes else { throw failure("An existing artifact differs; no file was overwritten.") }
            return
        }
        if try !SecureLocalFile.publishPrivate(bytes, at: path, replacingExisting: false) {
            let current = try SecureLocalFile.readBoundedRegularFile(at: path, maximumBytes: 16 * 1024 * 1024,
                requiresPrivateOwnership: true, subject: "Managed artifact")
            guard current == bytes else { throw failure("A concurrently published artifact differs.") }
        }
    }
    private static func prepareParent(_ path: String, managed: Bool) throws {
        let parent = URL(fileURLWithPath: path).deletingLastPathComponent()
        if managed { try ReleaseRecordArchive.directory(parent.path) }
        else { try AssetLibraryFiles.prepareDirectory(parent) }
    }
    private static func staged<T>(_ bytes: Data, read: (URL) throws -> T) throws -> T {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("pellar-input-" + UUID().uuidString.lowercased())
        try AssetLibraryFiles.prepareDirectory(directory)
        let file = directory.appendingPathComponent("input.json")
        defer { try? FileManager.default.removeItem(at: directory) }
        guard try SecureLocalFile.publishPrivate(bytes, at: file.path, replacingExisting: false) else { throw failure("Cannot stage structured input privately.") }
        return try read(file)
    }
    private static func exists(_ path: String) throws -> Bool {
        var metadata = stat()
        if lstat(path, &metadata) == 0 { return true }
        guard errno == ENOENT else { throw failure("Cannot inspect artifact path.") }
        return false
    }
    private static func requireHash(_ hash: String) throws {
        guard hash.count == 64, hash.allSatisfy({ $0.isASCII && ($0.isNumber || ("a"..."f").contains(String($0))) }) else { throw failure("Use a full lowercase SHA-256 plan hash.") }
    }
    private static func requirePath(_ path: String) throws {
        guard path.hasPrefix("/"), URL(fileURLWithPath: path).standardized.path == path else { throw failure("Artifact paths must be absolute and normalized.") }
    }
    private static func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    private static func failure(_ message: String) -> OpsError { .init(code: .configurationError, message: message) }
}
