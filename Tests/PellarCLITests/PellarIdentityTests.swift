import ArgumentParser
@testable import PellarCLI
import PellarCore
import PellarASC
import PellarExecution
import Foundation
import Testing

@Suite("Single Pellar namespace")
struct PellarIdentityTests {
    @Test("root, version, discovery, help and errors identify Pellar")
    func surfaces() async throws {
        for arguments in [["version"], ["--help"], ["commands"], ["api", "show"]] {
            let output = OutputLines()
            let code = await CLIRunner.run(root: PellarCommand.self, toolName: "pellar",
                arguments: arguments + ["--json"], channels: .init(out: output.append, err: { _ in }))
            let value = try JSONDecoder().decode(Envelope.self, from: Data(output.text.utf8))
            #expect(value.command.hasPrefix("pellar"))
            #expect(code == (arguments == ["api", "show"] ? 64 : 0))
            if arguments == ["version"], case .object(let data)? = value.data {
                #expect(data["tool"] == "pellar")
            }
        }
        #expect(PellarCommand.configuration.commandName == "pellar")
        #expect(OpsContextValue.standard.toolName == "pellar")
    }

    @Test("current machine namespace rejects historical profile-selection keys")
    func configuration() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = try LocalConfiguration.path(environment: ["HOME": root.path])
        #expect(path == root.appendingPathComponent(".config/pellar/config.json").path)
        #expect(LocalConfiguration.environmentKey == "PELLAR_CONFIG")
        let empty = LocalConfiguration.empty
        #expect(empty.defaultProfile == nil && empty.capabilityProfiles.isEmpty)
        let old: [String: Any] = ["schemaVersion": "pellar/1.0.0", "profiles": [:],
                                  "defaultProfiles": ["legacy-tool": "old"]]
        #expect(throws: (any Error).self) { try LocalConfiguration.decode(JSONSerialization.data(withJSONObject: old)) }
    }

    @Test("historical sealed plan schemas are rejected before hash validation")
    func sealedBoundary() throws {
        let object: [String: Any] = ["schemaVersion": "6.7.0"]
        #expect(throws: (any Error).self) { try ReleasePlanFile.decodePlan(JSONSerialization.data(withJSONObject: object)) }
        #expect(throws: (any Error).self) { try ReleasePlanFile.decodeSealedPredecessorPlan(JSONSerialization.data(withJSONObject: object)) }
        #expect(ReleasePlan.executableSealedSchemaVersions == ["pellar/1.0.0"])
    }
}
