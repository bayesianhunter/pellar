import CryptoKit
import Foundation
import Testing
import zlib
import PellarCore
import PellarASC
@testable import PellarCLI

private final class DownloadCount: @unchecked Sendable {
    let lock = NSLock()
    var value = 0
    func increment() { lock.withLock { value += 1 } }
}

@Suite("Schema commands refuse a newer Apple specification they cannot verify")
struct OfficialSpecificationFallbackTests {
    private let newer = Data(#"{"openapi":"3.0.1","info":{"version":"99.0"},"paths":{},"components":{"schemas":{}}}"#.utf8)

    private func run(_ arguments: [String], home: String, downloads: DownloadCount) async throws -> Envelope {
        let output = OutputLines(), archive = zip(newer)
        _ = await OfficialAPIOverrides.$environment.withValue(["HOME": home]) {
            await OfficialSpecificationDownload.$fetch.withValue({ _ in downloads.increment(); return archive }) {
                await CLIRunner.run(root: PellarCommand.self, toolName: "pellar", arguments: arguments + ["--json", "--non-interactive"],
                                    channels: .init(out: output.append, err: { _ in }))
            }
        }
        return try output.envelope()
    }

    @Test("a changed operation is refused with an upgrade message, and the newer file is cached once")
    func refusesAndCaches() async throws {
        let home = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let downloads = DownloadCount()

        let summary = try await run(["api", "summary"], home: home.path, downloads: downloads)
        guard case .object(let data)? = summary.data else { Issue.record("missing summary"); return }
        #expect(data["officialSpecification"] == ["mode": "not_cached"])

        for _ in 0..<2 {
            let show = try await run(["api", "show", "--method", "GET", "--path", "/v1/apps"], home: home.path, downloads: downloads)
            #expect(!show.ok && show.error?.code == "configuration_error")
            #expect(show.error?.message.contains("operation apps_getCollection") == true)
            #expect(show.error?.message.contains("Set PELLAR_OPENAPI_SPEC_PATH to the pinned JSON (SHA-256") == true)
        }
        #expect(downloads.value == 1)
        let hash = SHA256.hash(data: newer).map { String(format: "%02x", $0) }.joined()
        let cache = home.appendingPathComponent("Library/Caches/Pellar/OfficialAPI")
        #expect(try FileManager.default.contentsOfDirectory(atPath: cache.path).count == 1)

        let cached = try await run(["api", "summary"], home: home.path, downloads: downloads)
        guard case .object(let status)? = cached.data?.objectValue?["officialSpecification"] else { Issue.record("missing status"); return }
        #expect(status["mode"] == "fingerprint_verified" && status["origin"] == "cache" && status["sha256"] == .string(hash))
        #expect(status["unavailableOperations"] == .int(try OfficialAPICatalog.bundled().operations.count))
    }

    private func zip(_ payload: Data) -> Data {
        func number(_ value: Int, _ width: Int) -> Data { Data((0..<width).map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) }) }
        let name = Data("openapi.oas.json".utf8)
        let crc = Int(payload.withUnsafeBytes { crc32(0, $0.bindMemory(to: UInt8.self).baseAddress, uInt(payload.count)) })
        let member = number(crc, 4) + number(payload.count, 4) + number(payload.count, 4) + number(name.count, 2)
        let local = number(0x04034b50, 4) + Data(repeating: 0, count: 10) + member + number(0, 2) + name + payload
        let central = number(0x02014b50, 4) + Data(repeating: 0, count: 12) + member + Data(repeating: 0, count: 16) + name
        let end = number(0x06054b50, 4) + number(0, 4) + number(1, 2) + number(1, 2) + number(central.count, 4) + number(local.count, 4) + number(0, 2)
        return local + central + end
    }
}

private extension JSONValue {
    var objectValue: [String: JSONValue]? { if case .object(let value) = self { return value }; return nil }
}
