import Foundation
import PellarCore
@testable import PellarCLI
import Testing

@Suite("Documented capabilities match the version command")
struct CapabilityContractTests {
    private func contract() throws -> String {
        try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("docs/contract.md"), encoding: .utf8)
    }

    @Test("section 22.2 names exactly the capabilities pellar version reports")
    func capabilityList() throws {
        let text = try contract()
        let section = try #require(text.range(of: "### 22.2 Capabilities"))
        let start = try #require(text.range(of: "capabilities:", range: section.upperBound..<text.endIndex))
        let end = try #require(text.range(of: "All are", range: start.upperBound..<text.endIndex))
        let names = text[start.upperBound..<end.lowerBound].matches(of: /`([A-Za-z]+)`/).map { String($0.1) }
        #expect(Set(names) == Set(PellarCommand.capabilities.keys))
        #expect(names.count == PellarCommand.capabilities.count)
        #expect(PellarCommand.capabilities.values.allSatisfy { $0 == .implemented })
    }

    @Test("the example version envelope lists the same capabilities and statuses")
    func exampleEnvelope() throws {
        let text = try contract()
        let line = try #require(text.split(separator: "\n").first { $0.contains(#""data": { "tool": "pellar""#) })
        let data = try #require(line.range(of: #"{ "tool""#))
        let object = String(line[data.lowerBound...]).trimmingCharacters(in: CharacterSet(charactersIn: " ,"))
        guard case .object(let value) = try CanonicalJSON.value(from: Data(object.utf8)),
              case .object(let capabilities)? = value["capabilities"] else { Issue.record("Example envelope has no capabilities"); return }
        #expect(capabilities == PellarCommand.capabilities.mapValues { .string($0.rawValue) })
    }
}
