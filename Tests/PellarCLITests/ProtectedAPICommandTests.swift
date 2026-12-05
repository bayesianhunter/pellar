import PellarASC
import PellarCLI
import PellarCore
import Foundation
import Testing

private actor ProtectedCLIWire: ASCTransporting {
    var requests: [ASCRequest] = []
    let existing: Bool
    init(existing: Bool = false) { self.existing = existing }
    func send(_ request: ASCRequest) throws -> ASCResponse {
        requests.append(request)
        guard request.method == "GET" else { throw OpsError(code: .internalError, message: "Preparation attempted a write.") }
        let document: JSONValue
        switch request.path {
        case "/v1/apps/123": document = ["data": ["type": "apps", "id": "123", "attributes": ["bundleId": "com.example.synthetic"]]]
        case "/v1/apps/123/appStoreVersions":
            document = ["data": existing ? [["type": "appStoreVersions", "id": "draft-1", "attributes": ["versionString": "1.9.3", "platform": "IOS", "appVersionState": "PREPARE_FOR_SUBMISSION"]]] : []]
        case "/v2/appStoreVersionExperiments/experiment-1": document = ["data": ["type": "appStoreVersionExperiments", "id": "experiment-1", "attributes": ["state": "PREPARE_FOR_SUBMISSION"], "relationships": ["app": ["data": ["type": "apps", "id": "123"]]]]]
        case "/v2/appStoreVersionExperiments/experiment-1/appStoreVersionExperimentTreatments": document = ["data": []]
        default: throw OpsError(code: .internalError, message: "Unexpected synthetic read.")
        }
        return .init(statusCode: 200, headers: ["content-type": "application/json"], body: try CanonicalJSON.data(for: document))
    }
}
@Suite("Protected API CLI preparation uses current policy without creating consent", .enabled(if: ProcessInfo.processInfo.environment["PELLAR_OPENAPI_SPEC_PATH"] != nil, "Requires the pinned external Apple schema"))
struct ProtectedAPICommandTests {
    @Test("preparation uses no build or private key, identifies existing drafts and refuses registry holds", arguments: ["protected", "draft", "existing", "hold"])
    func prepare(_ scenario: String) async throws {
        let hold = scenario == "hold"
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString), registry = root.appendingPathComponent("registry")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: registry, withIntermediateDirectories: true)
        let descriptor: JSONValue = ["schemaVersion": "pellar/1.0.0", "id": "synthetic", "repository": ["host": "github.com", "path": "example/synthetic"],
            "xcode": ["kind": "project", "path": "Synthetic.xcodeproj", "scheme": "Synthetic", "configuration": "Release"],
            "expectedBundleIdentifier": "com.example.synthetic", "expectedTeamID": "SYNTHETIC1", "sourcePolicy": "AGENTS.md", "releaseEnabled": .bool(!hold), "ascAppID": "123"]
        try CanonicalJSON.data(for: descriptor).write(to: registry.appendingPathComponent("synthetic.json"))
        let inputURL = root.appendingPathComponent("input.json"), output = root.appendingPathComponent("plan.json")
        let input = APIOperationInput(operationID: ProtectedAPIAction.deleteUnstartedExperiment.operationID, path: ["id": "experiment-1"])
        try SecureLocalFile.writePrivate(CanonicalJSON.data(for: input), to: inputURL.path)
        let wire = ProtectedCLIWire(existing: scenario == "existing"), lines = OutputLines()
        let args = scenario == "protected"
            ? ["api", "plan", "prepare", "--project", "synthetic", "--input", inputURL.path, "--output", output.path, "--registry-directory", registry.path, "--json", "--non-interactive"]
            : ["app-store-versions", "prepare-draft", "--project", "synthetic", "--marketing-version", "1.9.3", "--output", output.path, "--registry-directory", registry.path, "--json", "--non-interactive"]
        let exit = await ASCOverrides.$environment.withValue(["HOME": "/nonexistent", "ASC_ISSUER_ID": "synthetic-issuer", "ASC_KEY_ID": "SYNTHKEY01", "ASC_PRIVATE_KEY_PATH": "/never-read.p8"]) {
            await ASCOverrides.$transport.withValue(wire) {
                await CLIRunner.run(root: PellarCommand.self, toolName: "pellar", arguments: args, channels: .init(out: lines.append, err: { _ in }))
            }
        }
        let envelope = try lines.envelope()
        #expect(envelope.command == (scenario == "protected" ? "pellar api plan prepare" : "pellar app-store-versions prepare-draft"))
        if hold {
            #expect(exit == 77 && !envelope.ok)
            #expect(await wire.requests.isEmpty)
            #expect(!FileManager.default.fileExists(atPath: output.path))
        } else if scenario == "existing" {
            #expect(exit == 0 && envelope.ok)
            #expect(!FileManager.default.fileExists(atPath: output.path))
            guard case .object(let data)? = envelope.data else { Issue.record("missing existing draft output"); return }
            #expect(data["disposition"] == "existing" && data["versionID"] == "draft-1" && data["remoteWrites"] == false)
            #expect(await wire.requests.allSatisfy { $0.method == "GET" })
        } else {
            #expect(exit == 0 && envelope.ok)
            let plan = try APIMutationFiles.readPlan(at: output, builder: OfficialAPICatalog.bundled().requestBuilder())
            guard case .protectedOperation(let context)? = plan.draft.policyContext else { Issue.record("missing fixed context"); return }
            #expect(context.appID == "123" && context.action == (scenario == "protected" ? .deleteUnstartedExperiment : .createDraftVersion))
            #expect(await wire.requests.allSatisfy { $0.method == "GET" })
            guard case .object(let data)? = envelope.data else { Issue.record("missing plan output"); return }
            #expect(data["remoteWrites"] == false && data["requiresDirectConfirmation"] == true)
        }
    }
}
