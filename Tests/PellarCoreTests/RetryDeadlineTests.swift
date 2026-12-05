import Foundation
import PellarCore
import Testing

@Suite("Rate-limit retry deadline recorded in journal evidence")
struct RetryDeadlineTests {
    private let now = Date(timeIntervalSince1970: 1_000)

    @Test("an ISO deadline rounds up to a whole second so it is never early; epoch keeps the fraction")
    func writesEvidence() {
        let start = Date(timeIntervalSince1970: 1_791_590_400.2)
        let deadline = RetryDeadline(seconds: 29, after: start)
        #expect(deadline.evidence(.iso) == ["retry_not_before": "2026-10-10T00:00:30.000Z"])
        #expect(deadline.evidence(.epoch) == ["resume_after_epoch": .double(start.timeIntervalSince1970 + 29)])
    }

    @Test("each encoding reads back the deadline it wrote")
    func roundTrips() throws {
        let deadline = RetryDeadline(seconds: 30, after: now)
        for encoding in [RetryDeadline.Encoding.iso, .epoch] {
            #expect(RetryDeadline(encoding, in: deadline.evidence(encoding)) == deadline)
        }
        #expect(RetryDeadline(.iso, in: deadline.evidence(.epoch)) == nil)
        #expect(RetryDeadline(.epoch, in: deadline.evidence(.iso)) == nil)
    }

    @Test("an ISO deadline must be a millisecond internet timestamp")
    func parsesISO() {
        #expect(RetryDeadline(.iso, in: ["retry_not_before": "2026-10-10T00:00:30.000Z"])?.date
            == Date(timeIntervalSince1970: 1_791_590_430))
        #expect(RetryDeadline(.iso, in: ["retry_not_before": "soon"]) == nil)
        #expect(RetryDeadline(.iso, in: ["retry_not_before": .int(1_030)]) == nil)
        #expect(RetryDeadline(.iso, in: [:]) == nil)
    }

    @Test("an epoch deadline reloads from an integer or a fraction")
    func parsesEpoch() {
        #expect(RetryDeadline(.epoch, in: ["resume_after_epoch": .int(1_030)])?.remainingSeconds(at: now) == 30)
        #expect(RetryDeadline(.epoch, in: ["resume_after_epoch": .double(1_030.5)])?.remainingSeconds(at: now) == 31)
        #expect(RetryDeadline(.epoch, in: ["resume_after_epoch": .string("1030")]) == nil)
    }

    @Test("remaining wait follows the injected clock and ends at the deadline")
    func remainingUsesClock() {
        let deadline = RetryDeadline(seconds: 30, after: now)
        #expect(deadline.remainingSeconds(at: now) == 30)
        #expect(deadline.remainingSeconds(at: now.addingTimeInterval(29.5)) == 1)
        #expect(deadline.remainingSeconds(at: now.addingTimeInterval(30)) == nil)
        #expect(deadline.remainingSeconds(at: now.addingTimeInterval(3_600)) == nil)
    }

    @Test("a far-future deadline waits the capped maximum")
    func clampsWait() {
        #expect(RetryDeadline(.epoch, in: ["resume_after_epoch": .double(1e300)])?.remainingSeconds(at: now)
            == RetryDeadline.maximumWaitSeconds)
        #expect(RetryDeadline(.epoch, in: ["resume_after_epoch": .int(.max)])?.remainingSeconds(at: now)
            == RetryDeadline.maximumWaitSeconds)
        #expect(RetryDeadline(.iso, in: ["retry_not_before": "9999-12-31T23:59:59.000Z"])?.remainingSeconds(at: now)
            == 253_402_299_799)
    }

    @Test("an ISO deadline past year 9999 is not recorded")
    func omitsUnrepresentableISO() {
        let deadline = RetryDeadline(seconds: Int(Int32.max) * 200, after: now)
        #expect(deadline.evidence(.iso).isEmpty)
        #expect(deadline.evidence(.epoch).count == 1)
    }

    @Test("only a 429 closure imposes a wait, and one without a deadline needs inspection")
    func closureWindow() {
        let deadline = RetryDeadline(seconds: 30, after: now)
        #expect(ZeroWriteClosure.retryWindow(["http_status": .int(429)]) == .requiresInspection)
        #expect(ZeroWriteClosure.retryWindow(["http_status": .int(429), "retry_not_before": "soon"]) == .requiresInspection)
        #expect(ZeroWriteClosure.retryWindow(["http_status": .int(429)].merging(deadline.evidence(.iso)) { _, new in new })
            == .until(deadline))
        #expect(ZeroWriteClosure.retryWindow(["http_status": .int(409)]) == nil)
        #expect(ZeroWriteClosure.retryWindow([:]) == nil)
    }
}
