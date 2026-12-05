import Foundation
@testable import PellarCore
import Testing

@Suite("Grant window")
struct GrantWindowTests {
    @Test("whole and fractional seconds name the same instant")
    func timestampForms() throws {
        let whole = try #require(GrantWindow.timestamp("2026-08-08T00:00:00Z"))
        #expect(GrantWindow.timestamp("2026-08-08T00:00:00.000Z") == whole)
        #expect(GrantWindow.timestamp("2026-08-08T00:00:00.250Z") == whole.addingTimeInterval(0.25))
        #expect(GrantWindow.timestamp("2026-08-08") == nil)
    }

    @Test("a window opens at authorization, closes at expiry and never inverts")
    func bounds() throws {
        let window = try #require(GrantWindow(authorizedAt: "2026-08-08T00:00:00Z", expiresAt: "2026-08-08T01:00:00.5Z"))
        let start = window.authorizedAt
        #expect(!window.isCurrent(at: start.addingTimeInterval(-1)))
        #expect(window.isCurrent(at: start))
        #expect(!window.isCurrent(at: window.expiresAt))
        #expect(window.permits(at: window.expiresAt, maximumDuration: 3601, allowingExpired: true))
        #expect(!window.permits(at: start, maximumDuration: 3600))
        #expect(GrantWindow(authorizedAt: "2026-08-08T00:00:00Z", expiresAt: "2026-08-08T00:00:00Z") == nil)
        #expect(GrantWindow(authorizedAt: "soon", expiresAt: "2026-08-08T00:00:00Z") == nil)
    }
}
