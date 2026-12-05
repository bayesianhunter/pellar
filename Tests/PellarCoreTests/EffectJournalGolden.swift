import CryptoKit
import Foundation
import PellarCore
import Testing

/// Byte-exact ledger fixtures: each lane's golden test writes one
/// representative journal and pins the SHA-256 of the bytes on disk.
enum EffectJournalGolden {
    static let runID = "0f1e2d3c-4b5a-4968-8778-695a4b3c2d1e"
    static let firstAttempt = "a1a1a1a1-0000-4000-8000-000000000001"
    static let secondAttempt = "a2a2a2a2-0000-4000-8000-000000000002"
    static let thirdAttempt = "a3a3a3a3-0000-4000-8000-000000000003"
    static let fourthAttempt = "a4a4a4a4-0000-4000-8000-000000000004"
    static let digest = String(repeating: "b", count: 64)

    static func sha256(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    static func expectPinned(_ bytes: Data, _ expected: String, sourceLocation: SourceLocation = #_sourceLocation) {
        let actual = sha256(bytes)
        #expect(actual == expected, "ledger bytes now hash to \(actual)", sourceLocation: sourceLocation)
    }

    static func encode(_ events: [EffectJournalEvent]) throws -> Data {
        var bytes = Data()
        for event in events { bytes.append(try CanonicalJSON.data(for: event)); bytes.append(10) }
        return bytes
    }

    static func kinds(_ bytes: Data) throws -> [String] {
        try bytes.split(separator: 10).map { try JSONDecoder().decode(EffectJournalEvent.self, from: Data($0)).kind.rawValue }
    }

    /// The single `started` line a store writes for a run ID it chose itself.
    static func expectStartedLine(_ bytes: Data?, runID: String, planHash: String, at: Date, schema: String) throws {
        let started = try EffectJournalEvent.make(sequence: 1, runID: runID, planHash: planHash, at: at, kind: .started,
            evidence: ["schema_version": .string(schema)])
        #expect(bytes == (try encode([started])))
    }
}
