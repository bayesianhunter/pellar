import PellarCore
import Foundation
import Testing

@Suite("Frozen error-code and exit-code tables")
struct ContractTableTests {
    @Test("error codes and exit codes match docs/contract.md exactly")
    func errorCodeTable() {
        let frozen: [(OpsErrorCode, String, Int32)] = [
            (.usageError, "usage_error", 64),
            (.interactionRequired, "interaction_required", 66),
            (.notImplemented, "not_implemented", 69),
            (.internalError, "internal_error", 70),
            (.transportError, "transport_error", 75),
            (.authenticationError, "authentication_error", 76),
            (.authorizationError, "authorization_error", 77),
            (.configurationError, "configuration_error", 78),
            (.rateLimited, "rate_limited", 79),
            (.remoteStateError, "remote_state_error", 80),
            (.integrityError, "integrity_error", 81),
        ]
        #expect(OpsErrorCode.allCases.count == frozen.count)
        for (code, rawValue, exitCode) in frozen {
            #expect(code.rawValue == rawValue)
            #expect(code.exitCode == exitCode)
        }
    }

    @Test("one Pellar version")
    func versions() throws {
        #expect(ContractInfo.version == "0.66.0")
        // Keeps the documented example envelope in step with the code.
        let contract = try String(
            contentsOf: URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent()
                .appendingPathComponent("docs").appendingPathComponent("contract.md"),
            encoding: .utf8
        )
        #expect(contract.contains("\"version\": \"\(ContractInfo.version)\""))
        #expect(contract.contains("\"contractVersion\": \"\(ContractInfo.version)\""))
        #expect(!contract.contains("currently 0.0."))
    }
}
