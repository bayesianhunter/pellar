import Foundation
import Testing
import zlib
@testable import PellarCore

@Suite("Apple OpenAPI is resolved only when requested")
struct OfficialAPISpecificationSourceTests {
    private let raw = Data(#"{"info":{"version":"4.6"}}"#.utf8)

    private func fixture(_ body: (URL, OfficialAPISpecificationLock) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let lock = OfficialAPISpecificationLock(schemaVersion: "pellar/1.0.0", specVersion: "4.6",
            specSHA256: OfficialAPISpecificationSource.sha256(raw),
            sourceURL: "https://developer.apple.com/sample-code/app-store-connect/app-store-connect-openapi-specification.zip")
        try await body(root, lock)
    }

    @Test("the first schema request caches verified bytes and the second stays offline")
    func cachesExactlyOnce() async throws {
        try await fixture { root, lock in
            let env = ["HOME": root.path]
            let first = try await OfficialAPISpecificationSource.resolve(lock: lock, environment: env) { url in
                #expect(url.absoluteString == lock.sourceURL)
                return zip(raw)
            }
            #expect(first.downloaded)
            #expect(first.bytes == raw)
            let second = try await OfficialAPISpecificationSource.resolve(lock: lock, environment: env) { _ in
                Issue.record("A valid cache must not download again")
                return Data()
            }
            #expect(!second.downloaded)
            #expect(second.bytes == raw)
            let file = root.appendingPathComponent("Library/Caches/Pellar/OfficialAPI/\(lock.specSHA256).json")
            #expect(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int == 0o600)
        }
    }

    @Test("bytes that are neither pinned nor an OpenAPI document, and malformed archives, are never cached", arguments: [true, false])
    func rejectsDrift(validZIP: Bool) async throws {
        try await fixture { root, lock in
            await #expect(throws: OpsError.self) {
                _ = try await OfficialAPISpecificationSource.resolve(lock: lock, environment: ["HOME": root.path]) { _ in
                    validZIP ? zip(raw + Data([32])) : Data("not a ZIP".utf8)
                }
            }
            #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("Library/Caches/Pellar/OfficialAPI").path))
        }
    }

    @Test("explicit local JSON must be the pinned bytes or an OpenAPI document and never downloads", arguments: [true, false])
    func explicitLocal(matches: Bool) async throws {
        try await fixture { root, lock in
            let file = root.appendingPathComponent("local.json")
            try (matches ? raw : raw + Data([32])).write(to: file)
            let load = {
                try await OfficialAPISpecificationSource.resolve(lock: lock,
                    environment: ["HOME": root.path, "PELLAR_OPENAPI_SPEC_PATH": file.path]) { _ in
                        Issue.record("Explicit input must never download")
                        return Data()
                    }
            }
            if matches { #expect(try await load().bytes == raw) }
            else { await #expect(throws: OpsError.self) { _ = try await load() } }
        }
    }

    @Test("an unusable cache is reported as configuration and cannot trigger a fetch")
    func invalidCache() async throws {
        try await fixture { root, lock in
            let invalid = root.appendingPathComponent("not-a-directory")
            try Data().write(to: invalid)
            let error = await #expect(throws: OpsError.self) {
                _ = try await OfficialAPISpecificationSource.resolve(lock: lock, environment: ["HOME": invalid.path]) { _ in
                    Issue.record("Invalid cache location attempted a download")
                    return Data()
                }
            }
            #expect(error?.code == .configurationError)
            #expect(error?.message.contains("PELLAR_OPENAPI_SPEC_PATH") == true)
        }
    }

    private let newer = Data(#"{"openapi":"3.0.1","info":{"version":"4.7"},"paths":{}}"#.utf8)

    private func cacheFile(_ root: URL, _ name: String) -> URL {
        root.appendingPathComponent("Library/Caches/Pellar/OfficialAPI/" + name)
    }

    @Test("a newer Apple file is stored as one checksummed compatible snapshot and reused offline")
    func cachesNewerFile() async throws {
        try await fixture { root, lock in
            let env = ["HOME": root.path]
            let first = try await OfficialAPISpecificationSource.resolve(lock: lock, environment: env) { _ in zip(newer) }
            let hash = OfficialAPISpecificationSource.sha256(newer)
            #expect(first.downloaded && !first.pinned && first.sha256 == hash)
            let snapshot = cacheFile(root, lock.specSHA256 + ".compatible-cache")
            #expect(try Data(contentsOf: snapshot) == Data((hash + "\n").utf8) + newer)
            #expect(!FileManager.default.fileExists(atPath: cacheFile(root, lock.specSHA256 + ".json").path))
            let second = try await OfficialAPISpecificationSource.resolve(lock: lock, environment: env) { _ in
                Issue.record("A verified newer cache must not download again")
                return Data()
            }
            #expect(second.origin == .cache && !second.pinned && second.bytes == newer)
            let local = try OfficialAPIOverrides.$environment.withValue(env) { try OfficialAPISpecificationSource.local(lock: lock) }
            #expect(local.sha256 == hash)
        }
    }

    @Test("refresh reuses one compatible cache file", arguments: ["fresh", "reverted", "offline", "superseded", "replacement"])
    func refreshesNewerFile(_ scenario: String) async throws {
        try await fixture { root, lock in
            let env = ["HOME": root.path], hash = OfficialAPISpecificationSource.sha256(newer)
            _ = try await OfficialAPISpecificationSource.resolve(lock: lock, environment: env) { _ in zip(newer) }
            let snapshot = cacheFile(root, lock.specSHA256 + ".compatible-cache")
            let replacement = Data(#"{"openapi":"3.0.1","info":{"version":"4.8"},"paths":{}}"#.utf8)
            let replacementRecord = Data((OfficialAPISpecificationSource.sha256(replacement) + "\n").utf8) + replacement
            if scenario != "fresh" {
                try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-2 * 86_400)], ofItemAtPath: snapshot.path)
            }
            var downloads = 0
            let resolved = try await OfficialAPISpecificationSource.resolve(lock: lock, environment: env) { _ in
                downloads += 1
                if scenario == "superseded" {
                    try SecureLocalFile.publishPrivate(replacementRecord, at: snapshot.path, replacingExisting: true)
                    try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-2 * 86_400)], ofItemAtPath: snapshot.path)
                }
                if scenario == "offline" || scenario == "superseded" { throw URLError(.notConnectedToInternet) }
                return zip(scenario == "replacement" ? replacement : raw)
            }
            #expect(downloads == (scenario == "fresh" ? 0 : 1))
            #expect(resolved.pinned == (scenario == "reverted"))
            if scenario == "superseded" || scenario == "replacement" {
                #expect(try Data(contentsOf: snapshot) == replacementRecord)
                #expect(try FileManager.default.contentsOfDirectory(atPath: snapshot.deletingLastPathComponent().path) == [snapshot.lastPathComponent])
            }
            if scenario == "offline" || scenario == "superseded" {
                #expect(resolved.sha256 == hash && resolved.origin == .cache)
                let modified = try FileManager.default.attributesOfItem(atPath: snapshot.path)[.modificationDate] as? Date
                #expect(modified.map { Date().timeIntervalSince($0) < 3_600 } == true)
            }
        }
    }

    @Test("a damaged pinned cache is replaced atomically by a fresh verified download",
          arguments: ["truncated", "foreign", "loosened", "symlink", "loosenedDirectory", "loosenedEmptyDirectory"])
    func replacesDamagedCache(_ damage: String) async throws {
        try await fixture { root, lock in
            let file = cacheFile(root, lock.specSHA256 + ".json"), directory = file.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            switch damage {
            case "truncated": try raw.prefix(5).write(to: file)
            case "foreign": try newer.write(to: file)
            case "symlink":
                let elsewhere = root.appendingPathComponent("elsewhere.json")
                try raw.write(to: elsewhere)
                try FileManager.default.createSymbolicLink(at: file, withDestinationURL: elsewhere)
            case "loosenedEmptyDirectory": break
            default: try raw.write(to: file)
            }
            if damage != "symlink" && damage != "loosenedEmptyDirectory" {
                try FileManager.default.setAttributes([.posixPermissions: damage == "loosened" ? 0o644 : 0o600], ofItemAtPath: file.path)
            }
            try FileManager.default.setAttributes([.posixPermissions: damage.hasPrefix("loosened") && damage != "loosened" ? 0o755 : 0o700], ofItemAtPath: directory.path)
            var downloads = 0
            let resolved = try await OfficialAPISpecificationSource.resolve(lock: lock, environment: ["HOME": root.path]) { _ in
                downloads += 1
                return zip(raw)
            }
            #expect(resolved.pinned && resolved.bytes == raw)
            #expect(downloads == (damage == "loosenedDirectory" ? 0 : 1))
            if damage == "loosenedEmptyDirectory" {
                #expect(try FileManager.default.attributesOfItem(atPath: directory.path)[.posixPermissions] as? Int == 0o700)
            }
            if damage != "loosenedDirectory" {
                let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
                #expect(attributes[.type] as? FileAttributeType == .typeRegular)
                #expect(attributes[.posixPermissions] as? Int == 0o600)
                #expect(try Data(contentsOf: file) == raw)
            }
        }
    }

    @Test("a dangling or mismatched newer-file pointer is ignored and replaced", arguments: [true, false])
    func damagedPointer(dangling: Bool) async throws {
        try await fixture { root, lock in
            let hash = OfficialAPISpecificationSource.sha256(newer)
            let directory = cacheFile(root, "pointer").deletingLastPathComponent()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try SecureLocalFile.publishPrivate(Data(hash.utf8), at: cacheFile(root, lock.specSHA256 + ".compatible").path, replacingExisting: true)
            if !dangling { try SecureLocalFile.publishPrivate(newer + Data([32]), at: cacheFile(root, hash + ".json").path, replacingExisting: true) }
            let resolved = try await OfficialAPISpecificationSource.resolve(lock: lock, environment: ["HOME": root.path]) { _ in zip(newer) }
            #expect(resolved.downloaded && resolved.sha256 == hash)
            #expect(try Data(contentsOf: cacheFile(root, lock.specSHA256 + ".compatible-cache")) == Data((hash + "\n").utf8) + newer)
        }
    }

    @Test("an existing compatible pointer remains usable offline")
    func readsLegacyCompatibleFile() async throws {
        try await fixture { root, lock in
            let hash = OfficialAPISpecificationSource.sha256(newer)
            let pointer = cacheFile(root, lock.specSHA256 + ".compatible")
            try FileManager.default.createDirectory(at: pointer.deletingLastPathComponent(), withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            try SecureLocalFile.publishPrivate(Data(hash.utf8), at: pointer.path, replacingExisting: true)
            try SecureLocalFile.publishPrivate(newer, at: cacheFile(root, hash + ".json").path, replacingExisting: true)
            let result = try await OfficialAPISpecificationSource.resolve(lock: lock, environment: ["HOME": root.path]) { _ in
                Issue.record("A verified legacy cache should remain usable")
                return Data()
            }
            #expect(result.bytes == newer && result.origin == .cache)
        }
    }

    @Test("an unwritable cache names the cache path rather than an upgrade")
    func unwritableCache() async throws {
        try await fixture { root, lock in
            let blocked = cacheFile(root, lock.specSHA256 + ".json")
            try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: true)
            try Data().write(to: blocked.appendingPathComponent("occupied"))
            let error = await #expect(throws: OpsError.self) {
                _ = try await OfficialAPISpecificationSource.resolve(lock: lock, environment: ["HOME": root.path]) { _ in zip(raw) }
            }
            #expect(error?.code == .configurationError)
            #expect(error?.message.contains(blocked.path) == true)
            #expect(error?.message.contains("Upgrade") == false)
        }
    }

    @Test("without a download, local resolution says how to populate the cache")
    func localWithoutCache() throws {
        try fixtureSync { root, lock in
            let error = #expect(throws: OpsError.self) {
                try OfficialAPIOverrides.$environment.withValue(["HOME": root.path]) { _ = try OfficialAPISpecificationSource.local(lock: lock) }
            }
            #expect(error?.message.contains("while online") == true)
        }
    }

    @Test("an explicit newer JSON is accepted for fingerprint verification")
    func explicitNewer() async throws {
        try await fixture { root, lock in
            let file = root.appendingPathComponent("newer.json")
            try newer.write(to: file)
            let resolved = try await OfficialAPISpecificationSource.resolve(lock: lock,
                environment: ["HOME": root.path, "PELLAR_OPENAPI_SPEC_PATH": file.path]) { _ in
                    Issue.record("Explicit input must never download")
                    return Data()
                }
            #expect(resolved.origin == .explicitPath && !resolved.pinned)
        }
    }

    private func fixtureSync(_ body: (URL, OfficialAPISpecificationLock) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try body(root, OfficialAPISpecificationLock(schemaVersion: "pellar/1.0.0", specVersion: "4.6",
            specSHA256: OfficialAPISpecificationSource.sha256(raw),
            sourceURL: "https://developer.apple.com/sample-code/app-store-connect/app-store-connect-openapi-specification.zip"))
    }

    @Test("the operation catalog ignores even an invalid schema override until schema is required")
    func offlineMetadata() throws {
        try OfficialAPIOverrides.$environment.withValue(["HOME": "/nonexistent", "PELLAR_OPENAPI_SPEC_PATH": "/nonexistent/invalid.json"]) {
            let catalog = try OfficialAPICatalog.bundled()
            #expect(catalog.operations.count == 1342)
            #expect(throws: OpsError.self) { _ = try catalog.requestBuilder() }
        }
    }

    private func zip(_ payload: Data) -> Data {
        func number(_ value: Int, _ width: Int) -> Data {
            Data((0..<width).map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) })
        }
        let name = Data("openapi.oas.json".utf8)
        let crc = Int(payload.withUnsafeBytes { crc32(0, $0.bindMemory(to: UInt8.self).baseAddress, uInt(payload.count)) })
        let member = number(crc, 4) + number(payload.count, 4) + number(payload.count, 4) + number(name.count, 2)
        let local = number(0x04034b50, 4) + Data(repeating: 0, count: 10) + member + number(0, 2) + name + payload
        let central = number(0x02014b50, 4) + Data(repeating: 0, count: 12) + member + Data(repeating: 0, count: 16) + name
        let end = number(0x06054b50, 4) + number(0, 4) + number(1, 2) + number(1, 2)
            + number(central.count, 4) + number(local.count, 4) + number(0, 2)
        return local + central + end
    }
}
