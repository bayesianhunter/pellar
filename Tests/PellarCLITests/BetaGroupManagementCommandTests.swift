import PellarASC
@testable import PellarCLI
import PellarCore
import CryptoKit
import Foundation
import Testing

private actor GroupPrepareWire: ASCTransporting {
    var methods: [String] = []
    func send(_ request: ASCRequest) throws -> ASCResponse {
        methods.append(request.method)
        if request.path == "/v1/apps/app-1" { return .init(statusCode: 200, body: Data(#"{"data":{"id":"app-1","type":"apps","attributes":{"bundleId":"com.example.app"}}}"#.utf8)) }
        if request.path == "/v1/betaGroups/group-1" { return .init(statusCode: 200, body: Data(#"{"data":{"id":"group-1","type":"betaGroups","attributes":{"name":"Beta","isInternalGroup":false,"hasAccessToAllBuilds":null,"publicLinkEnabled":false,"publicLinkLimitEnabled":false,"publicLinkLimit":null},"relationships":{"app":{"data":{"id":"app-1","type":"apps"}}}}}"#.utf8)) }
        throw OpsError(code: .internalError, message: "Unexpected prepare request")
    }
}
@Suite("Beta-group operator workflow")
struct BetaGroupManagementCommandTests {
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
    @Test("changing an invitation-only preview to a public link requires a limit decision and fresh consent")
    func publicLinkAfterClosedPreview() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let environment = ["HOME": root.path]
        func seal(_ name: String, link: [String: JSONValue]) async throws -> Envelope {
            var attributes: [String: JSONValue] = ["name": "Beta", "isInternalGroup": false, "hasAccessToAllBuilds": false]
            attributes.merge(link) { _, new in new }
            let draft = BetaGroupPlan.Draft(createdAt: "2026-01-01T00:00:00Z", appID: "app-1",
                bundleID: "com.example.app", action: .create, attributes: attributes)
            let input = root.appendingPathComponent("\(name).json")
            try AssetLibraryFiles.write(draft, to: input)
            return try await command(["beta-groups", "plan", "create", "--input", input.path,
                "--output", root.appendingPathComponent("\(name).plan").path], environment: environment)
        }
        func preview(_ name: String) async throws -> (plan: BetaGroupPlan, journal: BetaJournal) {
            let planURL = root.appendingPathComponent("\(name).plan"), journalURL = root.appendingPathComponent("\(name).journal")
            let args = ["--plan", planURL.path, "--journal", journalURL.path]
            let start = try await command(["beta-groups", "run", "start"] + args, environment: environment)
            try #require(start.ok)
            let template = try await command(["beta-groups", "plan", "authorization-template"] + args, environment: environment)
            guard case .object(let data)? = template.data, case .object(let authorization)? = data["authorization"] else {
                throw OpsError(code: .internalError, message: "Missing group preview or authorization template")
            }
            let plan = try BetaGroupFiles.plan(at: planURL)
            let journal = try BetaGroupJournalStore(url: journalURL).load(plan: plan)
            #expect(data["desired"] == .object(plan.desired))
            #expect(authorization["planHash"] == .string(plan.planHash) && authorization["runID"] == .string(journal.runID))
            #expect(data["requiresDirectConfirmation"] == true && authorization["confirmationText"] == .null)
            return (plan, journal)
        }

        let initial = try await seal("closed", link: [:])
        try #require(initial.ok)
        let closed = try await preview("closed")
        #expect(closed.plan.desired["publicLinkEnabled"] == false)

        let undecided = try await seal("undecided", link: ["publicLinkEnabled": true])
        #expect(undecided.error?.code == "configuration_error")
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("undecided.plan").path))

        let revised = try await seal("public", link: ["publicLinkEnabled": true, "publicLinkLimitEnabled": false])
        try #require(revised.ok)
        let stale = try await command(["beta-groups", "plan", "authorization-template",
            "--plan", root.appendingPathComponent("public.plan").path,
            "--journal", root.appendingPathComponent("closed.journal").path], environment: environment)
        #expect(!stale.ok && stale.error?.code == "integrity_error")
        let open = try await preview("public")
        #expect(open.plan.desired["publicLinkEnabled"] == true && open.plan.desired["publicLinkLimitEnabled"] == false)
        #expect(open.plan.desired["publicLinkLimit"] == nil)
        #expect(open.plan.planHash != closed.plan.planHash && open.journal.runID != closed.journal.runID)

        let now = Date()
        let grant = BetaGroupAuthorization(planHash: closed.plan.planHash, runID: closed.journal.runID,
            authorizationID: "closed-only", confirmationText: "Create the invitation-only Beta group",
            authorizedAt: ISO8601DateFormatter().string(from: now.addingTimeInterval(-10)),
            expiresAt: ISO8601DateFormatter().string(from: now.addingTimeInterval(3600)))
        try grant.authorize(plan: closed.plan, journal: closed.journal, at: now)
        #expect(throws: OpsError.self) { try grant.authorize(plan: open.plan, journal: open.journal, at: now) }
    }

    @Test("prepare reads only, then local plan/start/template/status require no ASC or secret values")
    func prepareAndAuthorize() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pellar-group-cli-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let patch = root.appendingPathComponent("patch.json"), draft = root.appendingPathComponent("draft.json"), planURL = root.appendingPathComponent("plan.json"), journalURL = root.appendingPathComponent("run.jsonl")
        try AssetLibraryFiles.write(JSONValue.object(["publicLinkEnabled": true, "publicLinkLimitEnabled": true, "publicLinkLimit": 100]), to: patch)
        let key = root.appendingPathComponent("synthetic.p8")
        try P256.Signing.PrivateKey().pemRepresentation.write(to: key, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: key.path)
        let environment = ["HOME": root.path, "ASC_ISSUER_ID": "synthetic-issuer", "ASC_KEY_ID": "SYNTHETIC", "ASC_PRIVATE_KEY_PATH": key.path]
        let wire = GroupPrepareWire()
        let prepared = try await command(["beta-groups", "prepare", "--app", "app-1", "--bundle-identifier", "com.example.app", "--group", "group-1", "--input", patch.path, "--output", draft.path], environment: environment, wire: wire)
        #expect(prepared.ok)
        #expect(await wire.methods == ["GET", "GET"])
        let sealed = try await command(["beta-groups", "plan", "create", "--input", draft.path, "--output", planURL.path], environment: ["HOME": root.path])
        #expect(sealed.ok)
        let plan = try BetaGroupFiles.plan(at: planURL)
        #expect(plan.draft.groupID == "group-1" && plan.desired["publicLinkLimit"] == 100)
        let args = ["--plan", planURL.path, "--journal", journalURL.path]
        let started = try await command(["beta-groups", "run", "start"] + args, environment: ["HOME": root.path])
        #expect(started.ok)
        let template = try await command(["beta-groups", "plan", "authorization-template"] + args, environment: ["HOME": root.path])
        #expect(template.ok)
        guard case .object(let data)? = template.data, case .object(let authorization)? = data["authorization"] else { Issue.record("Missing exact grant template"); return }
        #expect(data["requiresDirectConfirmation"] == true && authorization["confirmationText"] == .null)
        #expect(authorization["planHash"] == .string(plan.planHash))
        let store = BetaGroupJournalStore(url: journalURL), journal = try store.load(plan: plan)
        #expect(authorization["runID"] == .string(journal.runID))
        _ = try store.append(plan: plan, expectedHead: journal.head, at: Date(), kind: .intent, attemptID: UUID().uuidString.lowercased(),
            evidence: ["authorization_id": "consent-1", "authorization_sha256": .string(String(repeating: "a", count: 64)), "resource_id": "group-1"])
        let blocked = try await command(["beta-groups", "plan", "authorization-template"] + args, environment: ["HOME": root.path])
        #expect(!blocked.ok && blocked.error?.code == "interaction_required")
        let cancel = try await command(["beta-groups", "run", "cancel"] + args, environment: ["HOME": root.path])
        #expect(!cancel.ok)
    }
}
