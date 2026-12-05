import PellarASC
import PellarCore
import Foundation
import Testing
@testable import PellarCLI

private final class HealthWire: ASCTransporting, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [ASCRequest] = []
    let mode: String
    init(_ mode: String = "normal") { self.mode = mode }
    var requests: [ASCRequest] { lock.withLock { storage } }
    func send(_ request: ASCRequest) async throws -> ASCResponse {
        lock.withLock { storage.append(request) }
        let body: String
        if request.path == "/v1/builds/build/app" {
            body = "{\"data\":{\"type\":\"apps\",\"id\":\"\(mode == "wrongApp" ? "other" : "app")\",\"attributes\":{\"bundleId\":\"com.example.app\"}}}"
        } else if request.path == "/v1/builds/build" {
            body = #"{"data":{"type":"builds","id":"build","attributes":{"version":"6","processingState":"VALID"}}}"#
        } else if request.path.hasSuffix("/betaBuildUsages") {
            guard request.query.isEmpty else { throw OpsError(code: .remoteStateError, message: "Ungrouped build metrics reject limit.") }
            if mode == "forbidden" { return .init(statusCode: 403, body: Data(#"{"errors":[{"code":"FORBIDDEN","detail":"No metrics access"}]}"#.utf8)) }
            if mode == "empty" { body = #"{"data":[]}"# }
            else {
                let next = mode == "partial" ? #", "links":{"next":"https://api.appstoreconnect.apple.com/v1/builds/build/metrics/betaBuildUsages?cursor=NEXT"}"# : ""
                body = "{\"data\":[" + Self.usage + "]" + next + "}"
            }
        } else if request.path.contains("betaFeedback") {
            let type = request.path.hasSuffix("betaFeedbackCrashSubmissions") ? "betaFeedbackCrashSubmissions" : "betaFeedbackScreenshotSubmissions"
            body = "{\"data\":[{\"id\":\"feedback\",\"type\":\"\(type)\",\"attributes\":{\"email\":\"private-email@example.invalid\",\"comment\":\"private-comment\"},\"relationships\":{\"build\":{\"data\":{\"type\":\"builds\",\"id\":\"\(mode == "wrongFeedbackBuild" ? "other" : "build")\"}}}}]}"
            if mode == "feedbackPartial" {
                let object = try JSONSerialization.jsonObject(with: Data(body.utf8)) as! [String: Any]
                var paged = object
                paged["links"] = ["next": "https://api.appstoreconnect.apple.com" + request.path + "?cursor=NEXT"]
                return .init(statusCode: 200, body: try JSONSerialization.data(withJSONObject: paged))
            }
        } else { throw OpsError(code: .internalError, message: "Unexpected health request") }
        return .init(statusCode: 200, body: Data(body.utf8))
    }
    static let usage = #"{"type":"betaBuildUsages","dataPoints":[{"start":"2026-10-01","end":"2026-10-18","values":{"installCount":4,"sessionCount":100,"crashCount":3,"inviteCount":5,"feedbackCount":2}}]}"#
}

@Suite("exact-build TestFlight health evidence")
struct BuildHealthCommandTests {
    @Test("summary preserves missing, empty, partial, conflicting and zero-use evidence",
        arguments: ["normal", "missing", "negative", "empty", "partial", "multiple", "badWindow", "zero", "noCrashes"])
    func summary(mode: String) throws {
        var text = HealthWire.usage
        switch mode {
        case "missing": text = text.replacingOccurrences(of: "\"crashCount\":3", with: "\"crashCount\":null")
        case "negative": text = text.replacingOccurrences(of: "\"crashCount\":3", with: "\"crashCount\":-1")
        case "badWindow": text = text.replacingOccurrences(of: "2026-10-01", with: "2027-01-01")
        case "zero": text = text.replacingOccurrences(of: "\"sessionCount\":100", with: "\"sessionCount\":0").replacingOccurrences(of: "\"crashCount\":3", with: "\"crashCount\":0")
        case "noCrashes": text = text.replacingOccurrences(of: "\"crashCount\":3", with: "\"crashCount\":0")
        default: break
        }
        let item = try JSONDecoder().decode(ASCBetaBuildUsage.self, from: Data(text.utf8))
        let items = mode == "empty" ? [] : mode == "multiple" ? [item, item] : [item]
        let result = TestFlightHealthSummary.make(items: items,
            pagination: .init(count: items.count, hasMore: mode == "partial", nextCursor: mode == "partial" ? "NEXT" : nil))
        let expected = mode == "normal" ? "reported_crashes" : mode == "zero" ? "no_usage_observed"
            : mode == "noCrashes" ? "no_crashes_in_observed_sessions" : "insufficient_data"
        #expect(result["observation"] == .string(expected))
        if !["normal", "noCrashes"].contains(mode) { #expect(result["crashEventsPer100Sessions"] == .null) }
        if ["missing", "negative"].contains(mode), case .object(let counters)? = result["counters"] {
            #expect(counters["crashCount"] == .null)
        }
        if mode == "normal" { #expect(result["crashEventsPer100Sessions"] == .double(3)) }
    }

    @Test("missing usage resources cannot hide behind one valid zero-crash resource",
        arguments: ["missing", "null", "empty"], ["before", "after", "alone"])
    func incompleteUsageResource(shape: String, position: String) throws {
        let suffix = shape == "missing" ? "" : shape == "null" ? ",\"dataPoints\":null" : ",\"dataPoints\":[]"
        let incomplete = try JSONDecoder().decode(ASCBetaBuildUsage.self,
            from: Data(("{\"type\":\"betaBuildUsages\"" + suffix + "}").utf8))
        let valid = try JSONDecoder().decode(ASCBetaBuildUsage.self,
            from: Data(HealthWire.usage.replacingOccurrences(of: "\"crashCount\":3", with: "\"crashCount\":0").utf8))
        let items = position == "alone" ? [incomplete] : position == "before" ? [incomplete, valid] : [valid, incomplete]
        let result = TestFlightHealthSummary.make(items: items,
            pagination: .init(count: items.count, hasMore: false, nextCursor: nil))
        #expect(result["coverage"] == "incomplete_resources")
        #expect(result["observation"] == "insufficient_data")
        #expect(result["crashEventsPer100Sessions"] == .null)
        #expect(result["window"] == .object(["start": .null, "end": .null]))
        guard case .object(let counters)? = result["counters"] else { Issue.record("Missing counters"); return }
        #expect(counters.values.allSatisfy { $0 == .null })
    }

    @Test("CLI verifies app/build, uses only GET, scopes feedback and exposes no personal submissions",
        arguments: ["normal", "wrongApp", "forbidden", "empty", "partial", "feedbackPartial", "wrongFeedbackBuild"])
    func command(mode: String) async throws {
        let wire = HealthWire(mode), capture = OutputLines()
        let code = await ASCOverrides.$transport.withValue(wire) {
            await CLIRunner.run(root: PellarCommand.self, toolName: "pellar", arguments: [
                "builds", "health", "--app", "app", "--build", "build", "--limit", "1", "--json", "--non-interactive"
            ], channels: .init(out: { capture.append($0) }, err: { _ in }))
        }
        #expect(wire.requests.allSatisfy { $0.method == "GET" && $0.body == nil })
        #expect(!capture.text.contains("private-email") && !capture.text.contains("private-comment"))
        let envelope = try JSONDecoder().decode(Envelope.self, from: Data(capture.text.utf8))
        if ["wrongApp", "forbidden", "partial", "wrongFeedbackBuild"].contains(mode) {
            #expect(code != 0 && envelope.data == nil)
            if mode == "wrongApp" { #expect(wire.requests.count == 1) }
        } else {
            #expect(code == 0)
            guard case .object(let data)? = envelope.data else { Issue.record("missing health data"); return }
            #expect(data["releaseDecision"] == "not_assessed")
            for request in wire.requests where request.path.contains("betaFeedback") {
                #expect(request.query["filter[build]"] == "build")
                #expect(!request.query.values.contains(where: { $0.contains("email") || $0.contains("comment") }))
            }
            if mode == "feedbackPartial", case .object(let feedback)? = data["testerSubmittedFeedback"], case .object(let crashes)? = feedback["crashes"] {
                #expect(crashes["complete"] == false && crashes["observedSubmissionCount"] == 1)
            }
        }
    }
}
