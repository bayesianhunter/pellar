import Foundation
import PellarASC
import PellarCore
import Testing
@testable import PellarCLI

final class NewcomerCLIReplay: @unchecked Sendable {
    let root = URL(fileURLWithPath: "/private/tmp/pellar-newcomer-" + UUID().uuidString.lowercased())
    var registry: URL { root.appendingPathComponent("custom-registry") }
    var records: URL { root.appendingPathComponent("records") }
    let identity = APICredentialIdentity.individual(keyID: "scenario-individual")
    private let lock = NSLock()
    private var trace: [JSONValue] = []

    init(bundle: String, appID: String? = nil) throws {
        try AssetLibraryFiles.prepareDirectory(registry)
        var config = LocalConfiguration.empty
        config.profiles["chosen"] = .inline(identity: identity, privateKeyPath: root.appendingPathComponent("must-not-open.p8").path)
        config.profiles["fallback"] = .inline(identity: .team(issuerID: "wrong-default-issuer", keyID: "wrong-default-key"),
                                             privateKeyPath: root.appendingPathComponent("wrong-default.p8").path)
        config.defaultProfile = "fallback"
        config.registryDirectories = [registry.path]
        _ = try config.commit(replacing: nil, at: root.appendingPathComponent(".config/pellar/config.json").path)
        var project: [String: Any] = ["schemaVersion": "pellar/1.0.0", "id": "scenario",
            "repository": ["host": "gitlab.example.com", "path": "division/mobile/app"],
            "xcode": ["kind": "project", "path": "App.xcodeproj", "scheme": "Shipping", "configuration": "Store"],
            "expectedBundleIdentifier": bundle, "expectedTeamID": "TEAM123456", "sourcePolicy": "AGENTS.md",
            "releaseEnabled": true, "crashSymbols": NSNull(), "completion": ["githubRelease": "disabled"]]
        if let appID { project["ascAppID"] = appID }
        _ = try SecureLocalFile.publishPrivate(JSONSerialization.data(withJSONObject: project),
            at: registry.appendingPathComponent("scenario.json").path, replacingExisting: false)
    }

    var environment: [String: String] {
        ["HOME": root.path, "PELLAR_RECORDS_DIRECTORY": records.path, "ASC_ISSUER_ID": "irrelevant-ambient-team"]
    }
    var context: [String] { ["--project", "scenario", "--registry-directory", registry.path, "--profile", "chosen"] }
    func cleanup() { try? FileManager.default.removeItem(at: root) }

    func invoke(_ command: [String], wire: any ASCTransporting, success: Bool = true) async throws -> Envelope {
        var arguments = command.first == "pellar" ? Array(command.dropFirst()) : command
        if !arguments.contains("--json") { arguments.append("--json") }
        if !arguments.contains("--non-interactive") { arguments.append("--non-interactive") }
        let output = NewcomerOutput()
        let code = await ASCOverrides.$environment.withValue(environment) {
            await ASCOverrides.$transport.withValue(wire) {
                await CLIRunner.run(root: PellarCommand.self, toolName: "pellar", arguments: arguments,
                                    channels: .init(out: output.append, err: { _ in }))
            }
        }
        let envelope = try JSONDecoder().decode(Envelope.self, from: Data(output.text.utf8))
        let entry: JSONValue = ["command": .array((["pellar"] + arguments).map(JSONValue.string)),
                                "exitCode": .int(Int(code)), "envelope": try JSONValue.fromEncodable(envelope)]
        lock.withLock { trace.append(entry) }
        if success { #expect(code == 0, "CLI continuation failed: \(output.text)") }
        return envelope
    }

    static func data(_ envelope: Envelope) -> [String: JSONValue] {
        guard case .object(let data)? = envelope.data else { return [:] }
        return data
    }
    static func next(_ envelope: Envelope) throws -> [String] {
        guard case .object(let action)? = data(envelope)["nextAction"], action["kind"] == .string("run"),
              case .array(let command)? = action["command"] else {
            throw OpsError(code: .internalError, message: "Scenario requires an executable returned continuation.")
        }
        return try command.map { item in
            guard case .string(let value) = item else { throw OpsError(code: .internalError, message: "Continuation argv must contain strings.") }
            return value
        }
    }
    static func location(_ envelope: Envelope) throws -> (URL, URL) {
        guard case .object(let artifacts)? = data(envelope)["artifacts"], case .string(let plan)? = artifacts["planPath"],
              case .string(let journal)? = artifacts["journalPath"] else {
            throw OpsError(code: .internalError, message: "Scenario requires the returned exact managed paths.")
        }
        return (URL(fileURLWithPath: plan), URL(fileURLWithPath: journal))
    }
    func reachGrant(_ prepared: Envelope, wire: any ASCTransporting) async throws {
        var current = prepared
        for _ in 0..<4 {
            let command = try Self.next(current)
            #expect(!command.contains("apply") && !command.contains("resume"))
            #expect(command.contains("chosen"))
            current = try await invoke(command, wire: wire)
            if command.contains("authorization-template") { return }
        }
        throw OpsError(code: .internalError, message: "No authorization checkpoint in bounded CLI continuation chain.")
    }

    func pageGrant(_ plan: ProductPagePlan, journal: ProductPageJournal) throws -> URL {
        let now = Date(), action = plan.draft.operations[0].action
        let grant = ProductPageAuthorization(planHash: plan.planHash, runID: journal.runID, entries: [
            .init(authorizationID: "synthetic-direct-consent", action: action,
                  confirmationText: "Confirm only this exact synthetic effect after the recorded preview",
                  authorizedAt: ISO8601DateFormatter().string(from: now.addingTimeInterval(-1)),
                  expiresAt: ISO8601DateFormatter().string(from: now.addingTimeInterval(600)),
                  scopeSHA256: try ProductPageAuthorization.scope(plan: plan, action: action))])
        let path = root.appendingPathComponent(UUID().uuidString + ".authorization.json")
        _ = try SecureLocalFile.publishPrivate(CanonicalJSON.data(for: grant), at: path.path, replacingExisting: false)
        return path
    }

    func save(_ name: String, facts: [String: JSONValue]) throws {
        guard let directory = ProcessInfo.processInfo.environment["PELLAR_ACCEPTANCE_EVIDENCE_DIRECTORY"] else { return }
        let destination = URL(fileURLWithPath: directory)
        try AssetLibraryFiles.prepareDirectory(destination)
        var result = facts
        result["flowReachedEnd"] = result.removeValue(forKey: "completed")
        result["commands"] = .array(lock.withLock { trace })
        result["syntheticOnly"] = true
        _ = try SecureLocalFile.publishPrivate(CanonicalJSON.data(for: JSONValue.object(result)),
            at: destination.appendingPathComponent(name + ".json").path, replacingExisting: false)
    }
}

private final class NewcomerOutput: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    func append(_ line: String) { lock.withLock { lines.append(line) } }
    var text: String { lock.withLock { lines.joined(separator: "\n") } }
}
