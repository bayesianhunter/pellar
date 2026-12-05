import PellarCore
import Darwin
import Foundation
import Testing

@Suite("Protected API inputs reject blocking special files")
struct SecureRegularInputTests {
    @Test("a FIFO without a writer is rejected before any read")
    func fifo() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        #expect(mkfifo(url.path, 0o600) == 0)
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(throws: SecureLocalFile.Error.self) {
            _ = try SecureLocalFile.readBoundedRegularFileIfPresent(at: url.path, maximumBytes: 1024,
                requiresPrivateOwnership: true, subject: "synthetic API input")
        }
    }
}
