import PellarASC
@testable import PellarCLI
import PellarCore
import CryptoKit
import Foundation
import Testing

private actor DescriptionPrepareWire: ASCTransporting {
    var methods: [String] = []
    func send(_ request: ASCRequest) throws -> ASCResponse {
        methods.append(request.method)
        if request.path == "/v1/apps/app-1" { return .init(statusCode: 200, body: Data(#"{"data":{"id":"app-1","type":"apps","attributes":{"bundleId":"com.example.app"}}}"#.utf8)) }
        if request.method == "GET", request.path == "/v1/betaAppLocalizations" {
            guard request.query == ["filter[app]": "app-1", "include": "app", "limit": "200"] else { throw OpsError(code: .internalError, message: "Unsupported localization query") }
            return .init(statusCode: 200, body: Data(#"{"data":[{"id":"loc-1","type":"betaAppLocalizations","attributes":{"locale":"en-US","description":"Old text"},"relationships":{"app":{"data":{"id":"app-1","type":"apps"}}}}]}"#.utf8)) }
        throw OpsError(code: .internalError, message: "Unexpected prepare request")
    }
}
@Suite("Beta description operator workflow")
struct BetaDescriptionCommandTests {
    private func command(_ args: [String], environment: [String: String], wire: (any ASCTransporting)? = nil) async throws -> Envelope {
        let lines = OutputLines()
        _ = await ASCOverrides.$environment.withValue(environment) {
            await ASCOverrides.$transport.withValue(wire) {
                await CLIRunner.run(root: PellarCommand.self, toolName: "pellar", arguments: args + ["--json", "--non-interactive"],
                    channels: .init(out: lines.append, err: { _ in }))
            }
        }
        return try lines.envelope()
    }
    @Test("prepare reads only, then local plan/start/template/status require no ASC or secret values")
    func prepareAndAuthorize() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pellar-description-cli-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let patch = root.appendingPathComponent("patch.json"), draft = root.appendingPathComponent("draft.json"), planURL = root.appendingPathComponent("plan.json"), journalURL = root.appendingPathComponent("run.jsonl")
        try AssetLibraryFiles.write(JSONValue.object(["locale": "en-US", "description": "New full app description"]), to: patch)
        let key = root.appendingPathComponent("synthetic.p8")
        try P256.Signing.PrivateKey().pemRepresentation.write(to: key, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: key.path)
        let environment = ["HOME": root.path, "ASC_ISSUER_ID": "synthetic-issuer", "ASC_KEY_ID": "SYNTHETIC", "ASC_PRIVATE_KEY_PATH": key.path]
        let wire = DescriptionPrepareWire()
        let prepared = try await command(["beta-descriptions", "prepare", "--app", "app-1", "--bundle-identifier", "com.example.app", "--input", patch.path, "--output", draft.path], environment: environment, wire: wire)
        #expect(prepared.ok)
        #expect(await wire.methods == ["GET", "GET"])
        let sealed = try await command(["beta-descriptions", "plan", "create", "--input", draft.path, "--output", planURL.path], environment: ["HOME": root.path])
        #expect(sealed.ok)
        let plan = try BetaDescriptionFiles.plan(at: planURL)
        #expect(plan.draft.localizationID == "loc-1" && plan.desired["description"] == "New full app description")
        let args = ["--plan", planURL.path, "--journal", journalURL.path]
        let started = try await command(["beta-descriptions", "run", "start"] + args, environment: ["HOME": root.path])
        #expect(started.ok)
        let template = try await command(["beta-descriptions", "plan", "authorization-template"] + args, environment: ["HOME": root.path])
        #expect(template.ok)
        guard case .object(let data)? = template.data, case .object(let authorization)? = data["authorization"] else { Issue.record("Missing exact grant template"); return }
        #expect(data["requiresDirectConfirmation"] == true && authorization["confirmationText"] == .null)
        #expect(authorization["planHash"] == .string(plan.planHash))
        #expect(authorization["schemaVersion"] == .string("pellar/1.0.0"))
        let store = BetaDescriptionJournalStore(url: journalURL), journal = try store.load(plan: plan)
        #expect(authorization["runID"] == .string(journal.runID))
        _ = try store.append(plan: plan, expectedHead: journal.head, at: Date(), kind: .intent, attemptID: UUID().uuidString.lowercased(),
            evidence: ["authorization_id": "consent-1", "authorization_sha256": .string(String(repeating: "a", count: 64)), "resource_id": "loc-1"])
        let blocked = try await command(["beta-descriptions", "plan", "authorization-template"] + args, environment: ["HOME": root.path])
        #expect(!blocked.ok && blocked.error?.code == "interaction_required")
        let cancel = try await command(["beta-descriptions", "run", "cancel"] + args, environment: ["HOME": root.path])
        #expect(!cancel.ok)
    }
}
