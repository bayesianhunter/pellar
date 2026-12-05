import CryptoKit
import Darwin
import Foundation
enum JournalSchemaShape {
    private static let allowed: Set<String> = [
        "schemaVersion", "sequence", "eventID", "runID", "planHash", "occurredAt", "kind",
        "stepID", "attemptID", "evidence", "message", "retryAfterSeconds",
        "recoverySuggestion", "previousEventHash", "eventHash",
    ]

    static func rejectUnknownKeys(in data: Data) throws {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ReleaseJournalError(issues: ["journal event must be a JSON object"])
        }
        let unknown = root.keys.filter { !allowed.contains($0) }.sorted()
        guard unknown.isEmpty else {
            throw ReleaseJournalError(issues: ["unknown journal event keys: \(unknown)"])
        }
    }
}
