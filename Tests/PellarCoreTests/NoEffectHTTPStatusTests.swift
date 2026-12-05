import PellarCore
import Testing

@Suite("HTTP statuses proving a write took no effect")
struct NoEffectHTTPStatusTests {
    @Test("a 429 proves no effect only for lanes that record its retry deadline")
    func noEffectRules() {
        for status in [400, 401, 403, 404, 409, 422] {
            #expect(NoEffectHTTPStatus.refused(status) && NoEffectHTTPStatus.refusedOrRateLimited(status))
        }
        #expect(!NoEffectHTTPStatus.refused(429) && NoEffectHTTPStatus.refusedOrRateLimited(429))
        for status in [200, 302, 408, 500, 503] {
            #expect(!NoEffectHTTPStatus.refused(status) && !NoEffectHTTPStatus.refusedOrRateLimited(status))
        }
    }
}
