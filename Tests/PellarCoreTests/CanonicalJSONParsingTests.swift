import PellarCore
import Foundation
import Testing

@Suite("Canonical JSON input parsing")
struct CanonicalJSONParsingTests {
    @Test("integral boundaries do not wrap and scalars preserve JSON identity")
    func numericBoundaries() throws {
        let value = try CanonicalJSON.value(from: Data(#"[9223372036854775807,-9223372036854775808,9223372036854775808,9007199254740993,true,null]"#.utf8))
        #expect(value == .array([.int(Int.max), .int(Int.min), .double(9_223_372_036_854_775_808), .int(9_007_199_254_740_993), true, .null]))
        #expect(try CanonicalJSON.value(from: Data("null".utf8)) == .null)
        #expect(try CanonicalJSON.value(from: Data("1.0".utf8)) == 1)
    }
}
