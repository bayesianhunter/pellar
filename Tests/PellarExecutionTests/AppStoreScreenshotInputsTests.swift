import Darwin
import Foundation
import PellarCore
import PellarExecution
import Testing

@Suite("Shared preflight and upload screenshot input snapshots")
struct AppStoreScreenshotInputsTests {
    @Test("source snapshots verify hashes and reject changed, linked, special or oversized inputs")
    func sourceSafety() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("source.png")
        try Data("synthetic screenshot bytes".utf8).write(to: file)
        let hash = try ArtifactHashing.sha256(of: file)
        func validate(_ url: URL, _ digest: String = "") throws {
            try AppStoreScreenshotInputs.validate([.init(locale: "en-US", displayType: "APP_IPHONE_67",
                files: [.init(fileName: "source.png", path: url.path, sha256: digest.isEmpty ? hash : digest)])])
        }
        try validate(file)
        try Data("changed".utf8).write(to: file)
        #expect(throws: (any Error).self) { try validate(file) }
        let link = root.appendingPathComponent("link.png")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        #expect(throws: (any Error).self) { try validate(link) }
        #expect(throws: (any Error).self) { try validate(root) }
        #expect(throws: (any Error).self) { try validate(root.appendingPathComponent("missing.png")) }
        let fifo = root.appendingPathComponent("fifo.png")
        #expect(mkfifo(fifo.path, 0o600) == 0)
        #expect(throws: (any Error).self) { try validate(fifo) }
        let handle = try FileHandle(forWritingTo: file)
        try handle.truncate(atOffset: 50 * 1024 * 1024 + 1)
        try handle.close()
        #expect(throws: (any Error).self) { try validate(file) }
    }
}
