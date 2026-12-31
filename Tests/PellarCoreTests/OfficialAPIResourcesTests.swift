@testable import PellarCore
import Foundation
import Testing
import zlib

@Suite("Compressed official resources preserve evidence bytes")
struct OfficialAPIResourcesTests {
    private var root: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/PellarCore/Resources")
    }
    private func encode(_ input: Data) throws -> Data {
        var count = compressBound(uLong(input.count))
        var buffer = [UInt8](repeating: 0, count: Int(count))
        let status = input.withUnsafeBytes { source in
            buffer.withUnsafeMutableBytes { destination in
                compress2(destination.bindMemory(to: UInt8.self).baseAddress!, &count,
                    source.bindMemory(to: UInt8.self).baseAddress!, uLong(input.count), 9)
            }
        }
        #expect(status == Z_OK)
        return Data(buffer.prefix(Int(count)))
    }
    @Test("every shipped compressed resource decodes to its exact source bytes")
    func exactSourceBytes() throws {
        let plain = root.appendingPathComponent("OfficialAPI")
        let names = try FileManager.default.contentsOfDirectory(atPath: plain.path).filter { $0.hasSuffix(".json") }
        #expect(Set(names) == ["coverage.json", "openapi-lock.json", "settings-help.json"])
        #expect(throws: OpsError.self) { _ = try EmbeddedOfficialAPI.read("openapi.json") }
        for name in names {
            let raw = try Data(contentsOf: plain.appendingPathComponent(name))
            #expect(try EmbeddedOfficialAPI.read(name) == raw)
        }
        let policy = root.appendingPathComponent("../../../Vendor/pellar-api-universal-verification-policy.json")
        #expect(try EmbeddedOfficialAPI.read("universal-verification-policy.json") == Data(contentsOf: policy))
        #expect(try OfficialAPICatalog.bundled().operations.count == 1342)
    }
    @Test("truncated, invalid and trailing compressed input fails closed")
    func malformedInput() throws {
        let encoded = try encode(Data("exact evidence bytes".utf8))
        for bytes in [Data(), Data([255, 255, 255]), Data(encoded.dropLast()), encoded + Data([255]), encoded + encoded] {
            #expect(throws: OpsError.self) { _ = try OfficialAPIResources.decode(bytes) }
        }
        var corruptChecksum = encoded; corruptChecksum[corruptChecksum.count - 1] ^= 1
        #expect(throws: OpsError.self) { _ = try OfficialAPIResources.decode(corruptChecksum) }
    }
    @Test("decoded size is bounded while allowing the exact boundary")
    func outputBound() throws {
        let plain = Data(repeating: 65, count: 128 * 1024), encoded = try encode(plain)
        #expect(try OfficialAPIResources.decode(encoded, maximumDecodedBytes: plain.count) == plain)
        #expect(throws: OpsError.self) { _ = try OfficialAPIResources.decode(encoded, maximumDecodedBytes: plain.count - 1) }
        #expect(throws: OpsError.self) { _ = try OfficialAPIResources.decode(encoded, maximumDecodedBytes: 0) }
        #expect(throws: OpsError.self) { _ = try OfficialAPIResources.decode(Data(repeating: 0, count: OfficialAPIResources.maximumEncodedBytes + 1)) }
    }
}
