import PellarCore
import Darwin
import Foundation
import Testing

@Suite("private local files")
struct SecureLocalFileTests {
    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("secure-file-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test("the file is never published at a looser mode, and its directory is 0700")
    func writesPrivately() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appendingPathComponent("nested/draft.json")

        try SecureLocalFile.writePrivate(Data("{}".utf8), to: target.path)

        let fileMode = try #require(
            FileManager.default.attributesOfItem(atPath: target.path)[.posixPermissions]
                as? NSNumber
        )
        let directoryMode = try #require(
            FileManager.default.attributesOfItem(
                atPath: target.deletingLastPathComponent().path
            )[.posixPermissions] as? NSNumber
        )
        #expect(fileMode.int16Value == 0o600)
        #expect(directoryMode.int16Value == 0o700)
    }

    @Test("publishing without the directory step is still 0600, in both modes")
    func publishesPrivately() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        for (name, replacing) in [("replace.json", true), ("exclusive.json", false)] {
            let target = root.appendingPathComponent(name)
            #expect(try SecureLocalFile.publishPrivate(
                Data("{}".utf8), at: target.path, replacingExisting: replacing
            ))
            let mode = try #require(
                FileManager.default.attributesOfItem(atPath: target.path)[.posixPermissions]
                    as? NSNumber
            )
            #expect(mode.int16Value == 0o600)
        }
    }

    /// The refusal must be the rename itself, not an exists-check a racing writer could invalidate.
    @Test("an exclusive publish refuses an occupied path without touching it")
    func exclusivePublishRefusesOccupiedPath() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appendingPathComponent("plan.json")
        try Data("original".utf8).write(to: target)

        #expect(try SecureLocalFile.publishPrivate(
            Data("replacement".utf8), at: target.path, replacingExisting: false
        ) == false)
        #expect(try Data(contentsOf: target) == Data("original".utf8))

        let leftovers = try FileManager.default.contentsOfDirectory(atPath: root.path)
        #expect(leftovers == ["plan.json"])
    }

    @Test("published bytes are exact, from empty to many write chunks")
    func publishesExactBytes() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        for (name, bytes) in [("empty", Data()), ("large", Data((0..<300_000).map { UInt8($0 % 251) }))] {
            let target = root.appendingPathComponent(name)
            #expect(try SecureLocalFile.publishPrivate(bytes, at: target.path, replacingExisting: false))
            #expect(try Data(contentsOf: target) == bytes)
        }
    }

    @Test("a create that fails reports the protected-file error and leaves nothing behind")
    func failedCreateLeavesNothing() throws {
        let root = try temporaryDirectory()
        defer {
            chmod(root.path, 0o700)
            try? FileManager.default.removeItem(at: root)
        }
        try #require(chmod(root.path, 0o500) == 0)
        let target = root.appendingPathComponent("plan.json").path

        #expect(throws: SecureLocalFile.Error("Could not create the protected file at \(target)")) {
            try SecureLocalFile.publishPrivate(Data("{}".utf8), at: target, replacingExisting: true)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }

    @Test("a pre-planted world-readable file does not keep its mode")
    func replacesLoosePreexistingFile() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appendingPathComponent("draft.json")
        // Written then chmod'ed, the content would land at 0666 first.
        #expect(FileManager.default.createFile(
            atPath: target.path,
            contents: Data("old".utf8),
            attributes: [.posixPermissions: NSNumber(value: Int16(0o666))]
        ))

        try SecureLocalFile.writePrivate(Data("new".utf8), to: target.path)

        let mode = try #require(
            FileManager.default.attributesOfItem(atPath: target.path)[.posixPermissions]
                as? NSNumber
        )
        #expect(mode.int16Value == 0o600)
        #expect(try String(contentsOf: target, encoding: .utf8) == "new")
    }

    @Test("reads refuse symlinks, oversize files, and non-regular files")
    func readRefusesUnsafeInputs() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let real = root.appendingPathComponent("real.txt")
        try Data("hello".utf8).write(to: real)

        let link = root.appendingPathComponent("link.txt")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        #expect(throws: SecureLocalFile.Error.self) {
            _ = try SecureLocalFile.readBoundedRegularFile(
                at: link.path, maximumBytes: 1_024, subject: "input"
            )
        }
        #expect(throws: SecureLocalFile.Error.self) {
            _ = try SecureLocalFile.readBoundedRegularFile(
                at: real.path, maximumBytes: 2, subject: "input"
            )
        }
        #expect(throws: SecureLocalFile.Error.self) {
            _ = try SecureLocalFile.readBoundedRegularFile(
                at: root.path, maximumBytes: 1_024, subject: "input"
            )
        }
        #expect(throws: SecureLocalFile.Error.self) {
            _ = try SecureLocalFile.readBoundedRegularFile(
                at: "relative.txt", maximumBytes: 1_024, subject: "input"
            )
        }
        #expect(
            try SecureLocalFile.readBoundedRegularFile(
                at: real.path, maximumBytes: 1_024, subject: "input"
            ) == Data("hello".utf8)
        )
        #expect(
            try SecureLocalFile.readBoundedRegularFileIfPresent(
                at: root.appendingPathComponent("absent").path,
                maximumBytes: 1_024, subject: "input"
            ) == nil
        )
    }

    @Test("private ownership is enforced only when the caller asks for it")
    func privateOwnership() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let loose = root.appendingPathComponent("loose.txt")
        #expect(FileManager.default.createFile(
            atPath: loose.path,
            contents: Data("x".utf8),
            attributes: [.posixPermissions: NSNumber(value: Int16(0o644))]
        ))

        #expect(throws: SecureLocalFile.Error.self) {
            _ = try SecureLocalFile.readBoundedRegularFile(
                at: loose.path, maximumBytes: 16,
                requiresPrivateOwnership: true, subject: "sidecar"
            )
        }
        // Xcode's own logs keep their default mode and stay readable.
        #expect(
            try SecureLocalFile.readBoundedRegularFile(
                at: loose.path, maximumBytes: 16, subject: "log"
            ) == Data("x".utf8)
        )
    }
}
