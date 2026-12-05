import PellarASC
import PellarCLI
import PellarCore
import Foundation
import Testing

private struct ReadinessResult {
    let exitCode: Int32
    let stdout: [String]
    let stderr: [String]
    func envelope() throws -> Envelope {
        try JSONDecoder().decode(Envelope.self, from: Data(stdout.joined(separator: "\n").utf8))
    }
}

private func runReadiness(_ args: [String], transport: ScriptedTransport? = nil, json: Bool = true) async -> ReadinessResult {
    let out = OutputLines()
    let err = OutputLines()
    let code = await ASCOverrides.$transport.withValue(transport) {
        await CLIRunner.run(root: PellarCommand.self, toolName: "pellar", arguments: args + (json ? ["--json"] : []) + ["--non-interactive"],
            channels: OutputChannels(out: { out.append($0) }, err: { err.append($0) }))
    }
    return ReadinessResult(exitCode: code, stdout: out.lines, stderr: err.lines)
}

private func readResponse(_ body: String) -> ASCResponse { ASCResponse(statusCode: 200, body: Data(body.utf8)) }
private let availabilityRecord = #"{"data":{"type":"appAvailabilities","id":"availability-1","attributes":{"availableInNewTerritories":true}}}"#
private func availabilityRow(_ id: String, territory: String, available: Bool = true, statuses: [String] = ["AVAILABLE"]) throws -> [String: Any] {
    ["type": "territoryAvailabilities", "id": id,
     "attributes": ["available": available, "contentStatuses": statuses],
     "relationships": ["territory": ["data": ["type": "territories", "id": territory]]]]
}
private func availabilityPage(_ rows: [[String: Any]], next: String? = nil) throws -> ASCResponse {
    var body: [String: Any] = ["data": rows]
    if let next { body["links"] = ["next": "https://api.appstoreconnect.apple.com/v2/appAvailabilities/a/territoryAvailabilities?cursor=\(next)"] }
    return ASCResponse(statusCode: 200, body: try JSONSerialization.data(withJSONObject: body))
}

@Suite("ASC readiness commands are read-only and report evidence")
struct AppReadinessCommandTests {
    @Test("Performance emits its typed overview without interpreting absent insights as zero")
    func performance() async throws {
        let transport = ScriptedTransport([readResponse(#"{"version":"1.0","appMetadata":{"appId":"101","latestVersion":"2.0"},"categories":[],"insights":{"regressions":[{"metricCategory":"FUTURE_METRIC","summaryString":"Regression"}]}}"#)])
        let result = await runReadiness(["apps", "performance", "--app", "101", "--device-type", "iPhoneDuo", "--device-type", "iPhone"], transport: transport)
        #expect(result.exitCode == 0 && result.stdout.count == 1 && result.stderr.isEmpty)
        let envelope = try result.envelope()
        #expect(envelope.command == "pellar apps performance")
        guard case .object(let data)? = envelope.data, case .object(let overview)? = data["overview"],
              case .object(let insights)? = overview["insights"] else { Issue.record("Missing performance overview"); return }
        #expect(data["appId"] == "101")
        #expect(data["deviceTypes"] == .array(["iPhoneDuo", "iPhone"]))
        #expect(insights["trendingUp"] == nil)
        #expect(overview["categories"] == .array([]))
        #expect(transport.requests.first?.accept == "application/vnd.apple.xcode-overview+json")
        #expect(transport.requests.first?.query["filter[deviceType]"] == "iPhoneDuo,iPhone")
    }

    @Test("Performance command retains HTTP failure classification in one envelope")
    func performanceForbidden() async throws {
        let transport = ScriptedTransport([ASCResponse(statusCode: 403)])
        let result = await runReadiness(["apps", "performance", "--app", "101"], transport: transport)
        #expect(result.exitCode == OpsErrorCode.authorizationError.exitCode)
        #expect(result.stdout.count == 1)
        #expect(result.stderr.count == 1 && result.stderr[0].hasPrefix("error(authorization_error):"))
        #expect(try result.envelope().error?.code == OpsErrorCode.authorizationError.rawValue)
        #expect(transport.requests.count == 1 && transport.requests[0].method == "GET")
    }

    @Test("Territories list emits resumable pagination and original currency")
    func territories() async throws {
        let transport = ScriptedTransport([readResponse(#"{"data":[{"type":"territories","id":"HKG","attributes":{"currency":"HKD"}}],"links":{"next":"https://api.appstoreconnect.apple.com/v1/territories?cursor=n"}}"#)])
        let result = await runReadiness(["territories", "list", "--limit", "1", "--cursor", "old"], transport: transport)
        #expect(result.exitCode == 0)
        #expect(try result.envelope().data == .object([
            "items": .array([.object(["id": "HKG", "currency": "HKD"])]),
            "pagination": .object(["count": 1, "hasMore": true, "nextCursor": "n"]),
        ]))
        #expect(transport.requests == [ASCRequest(path: "/v1/territories", query: ["limit": "1", "cursor": "old"])])
    }

    @Test("App availability reports configured choice separately from a blocking content status")
    func availability() async throws {
        let transport = ScriptedTransport([
            readResponse(availabilityRecord),
            try availabilityPage([availabilityRow("row-cn", territory: "CHN", statuses: ["ICP_NUMBER_MISSING"])]),
        ])
        let result = await runReadiness(["apps", "availability", "--app", "101", "--limit", "5"], transport: transport)
        #expect(result.exitCode == 0)
        guard case .object(let data)? = try result.envelope().data,
              case .array(let rows)? = data["items"], case .object(let row)? = rows.first else { Issue.record("Missing availability rows"); return }
        #expect(data["availableInNewTerritories"] == true)
        #expect(row["territory"] == "CHN")
        #expect(row["available"] == true)
        #expect(row["contentStatuses"] == .array(["ICP_NUMBER_MISSING"]))
        #expect(row["observedStatus"] == "blocked")
        #expect(transport.requests.allSatisfy { $0.method == "GET" && $0.body == nil })
    }

    @Test("Preflight follows all pages, retains unknown statuses, and treats absent targets as unknown")
    func preflightMixedTargets() async throws {
        let transport = ScriptedTransport([
            readResponse(availabilityRecord),
            try availabilityPage([availabilityRow("row-us", territory: "USA")], next: "next"),
            try availabilityPage([
                availabilityRow("row-cn", territory: "CHN", statuses: ["ICP_NUMBER_MISSING"]),
                availabilityRow("row-sg", territory: "SGP", statuses: ["FUTURE_RULE"]),
            ]),
        ])
        let result = await runReadiness(["apps", "availability-preflight", "--app", "101", "--territory", "USA", "--territory", "CHN", "--territory", "SGP", "--territory", "HKG"], transport: transport)
        #expect(result.exitCode == 0)
        guard case .object(let data)? = try result.envelope().data,
              case .array(let targets)? = data["targets"] else { Issue.record("Missing preflight targets"); return }
        #expect(data["allRequestedCurrentlyAvailable"] == false)
        #expect(data["observationScope"] == "current_storefront_availability")
        let statuses = targets.compactMap { item -> JSONValue? in
            guard case .object(let row) = item else { return nil }
            return row["observedStatus"]
        }
        #expect(statuses == ["available", "blocked", "unknown", "unknown"])
        guard case .object(let missing) = targets[3] else { Issue.record("Missing target row"); return }
        #expect(missing["available"] == .null && missing["reason"] == "territory_not_returned")
        #expect(transport.requests.count == 3)
        #expect(transport.requests[2].query["cursor"] == "next")
        #expect(transport.requests.allSatisfy { $0.method == "GET" && $0.body == nil })
    }

    @Test("Preflight all-available signal requires positive content evidence for every requested territory")
    func preflightAllAvailable() async throws {
        let transport = ScriptedTransport([
            readResponse(availabilityRecord),
            try availabilityPage([availabilityRow("row-us", territory: "USA"), availabilityRow("row-hk", territory: "HKG")]),
        ])
        let result = await runReadiness(["apps", "availability-preflight", "--app", "101", "--territory", "USA", "--territory", "HKG"], transport: transport)
        guard case .object(let data)? = try result.envelope().data else { Issue.record("Missing preflight result"); return }
        #expect(data["allRequestedCurrentlyAvailable"] == true)
        #expect(data["portalOnlyChecks"] == .array([]))
    }

    @Test("Mainland preflight keeps both website declarations unverified regardless of availability",
          arguments: ["AVAILABLE", "ICP_NUMBER_MISSING", "missing"])
    func mainlandCompliance(status: String) async throws {
        let rows = status == "missing" ? [] : [try availabilityRow("row-cn", territory: "CHN", statuses: [status])]
        let transport = ScriptedTransport([readResponse(availabilityRecord), try availabilityPage(rows)])
        let result = await runReadiness(["apps", "availability-preflight", "--app", "101", "--territory", "CHN"], transport: transport)
        #expect(result.exitCode == 0)
        guard case .object(let data)? = try result.envelope().data,
              case .array(let checks)? = data["portalOnlyChecks"] else { Issue.record("Missing mainland checks"); return }
        #expect(data["allRequestedCurrentlyAvailable"] == .bool(status == "AVAILABLE"))
        #expect(checks.count == 2)
        let settings = checks.compactMap { check -> JSONValue? in
            guard case .object(let row) = check else { return nil }
            return row["setting"]
        }
        #expect(settings == ["aiGeneratedOrSyntheticContent", "securityAssessment"])
        for check in checks {
            guard case .object(let row) = check, case .string(let action)? = row["action"] else {
                Issue.record("Missing website handoff"); continue
            }
            #expect(row["territory"] == "CHN")
            #expect(row["status"] == "not_verified_by_public_api")
            #expect(row["source"] == "https://developer.apple.com/help/app-store-connect/manage-compliance-information/view-china-mainland-compliance-information")
            for instruction in ["Account Holder or Admin", "App Compliance", "Yes/No", "Active", "No public API", "https://appstoreconnect.apple.com/"] {
                #expect(action.contains(instruction))
            }
        }
        #expect(transport.requests.count == 2)
        #expect(transport.requests.allSatisfy { $0.method == "GET" && $0.body == nil })
    }

    @Test("Human mainland preflight shows both website handoffs even when currently available")
    func mainlandComplianceHumanOutput() async throws {
        let transport = ScriptedTransport([
            readResponse(availabilityRecord), try availabilityPage([availabilityRow("row-cn", territory: "CHN")]),
        ])
        let result = await runReadiness(["apps", "availability-preflight", "--app", "101", "--territory", "CHN"], transport: transport, json: false)
        #expect(result.exitCode == 0)
        let output = result.stdout.joined(separator: "\n")
        for text in ["AI-Generated or Synthetic Content", "Security Assessment", "not_verified_by_public_api", "App Compliance", "does not verify these declarations"] {
            #expect(output.contains(text))
        }
    }

    @Test("Mainland rows outside explicit release targets do not add mainland declaration checks")
    func mainlandNotTargeted() async throws {
        let transport = ScriptedTransport([
            readResponse(availabilityRecord),
            try availabilityPage([availabilityRow("row-cn", territory: "CHN"), availabilityRow("row-us", territory: "USA")]),
        ])
        let result = await runReadiness(["apps", "availability-preflight", "--app", "101", "--territory", "USA"], transport: transport)
        guard case .object(let data)? = try result.envelope().data else { Issue.record("Missing preflight result"); return }
        #expect(data["portalOnlyChecks"] == .array([]))
        #expect(data["allRequestedCurrentlyAvailable"] == true)
    }

    @Test("Invalid territory targets stop before credentials or transport",
          arguments: [[], ["--territory", "usa"], ["--territory", "US"], ["--territory", "ＵＳＡ"], ["--territory", "USA", "--territory", "USA"]])
    func invalidTargets(args: [String]) async throws {
        let transport = ScriptedTransport([])
        let result = await runReadiness(["apps", "availability-preflight", "--app", "101"] + args, transport: transport)
        #expect(result.exitCode == OpsErrorCode.usageError.exitCode)
        #expect(try result.envelope().error?.code == OpsErrorCode.usageError.rawValue)
        #expect(transport.requests.isEmpty)
    }

    @Test("Preflight rejects duplicate territories and missing relationship evidence",
          arguments: [
            #"{"data":[{"id":"row-1"}]}"#,
            #"{"data":[{"id":"row-1","relationships":{"territory":{"data":{"type":"territories","id":"USA"}}}},{"id":"row-2","relationships":{"territory":{"data":{"type":"territories","id":"USA"}}}}]}"#,
        ])
    func preflightAmbiguousRows(body: String) async throws {
        let transport = ScriptedTransport([readResponse(availabilityRecord), readResponse(body)])
        let result = await runReadiness(["apps", "availability-preflight", "--app", "101", "--territory", "USA"], transport: transport)
        #expect(result.exitCode == OpsErrorCode.remoteStateError.exitCode)
        #expect(try result.envelope().error?.code == OpsErrorCode.remoteStateError.rawValue)
    }

    @Test("Preflight refuses a bounded but incomplete listing")
    func preflightTruncatedList() async throws {
        let rows = (0..<PagingOptions.maxLimit).map { ["id": "row-\($0)"] }
        let transport = ScriptedTransport([readResponse(availabilityRecord), try availabilityPage(rows, next: "remaining")])
        let result = await runReadiness(["apps", "availability-preflight", "--app", "101", "--territory", "USA"], transport: transport)
        #expect(result.exitCode == OpsErrorCode.remoteStateError.exitCode)
        #expect(try result.envelope().error?.message.contains("complete territory listing") == true)
    }

    @Test("Subscription inspect emits market and multi-seat attributes without discarding future values")
    func subscriptionFields() async throws {
        let transport = ScriptedTransport([
            readResponse(#"{"data":[{"id":"group","attributes":{"referenceName":"Pro"}}]}"#),
            readResponse(#"{"data":[{"id":"sub","attributes":{"marketSettings":["APP_STORE","APPLE_BUSINESS","FUTURE_MARKET"],"multiSeatStatus":"FUTURE_STATUS"}}]}"#),
            readResponse(#"{"data":[]}"#), readResponse(#"{"data":[]}"#), readResponse(#"{"data":[]}"#),
        ])
        let result = await runReadiness(["subscriptions", "inspect", "--app", "101", "--territory", "USA"], transport: transport)
        #expect(result.exitCode == 0)
        guard case .object(let data)? = try result.envelope().data,
              case .array(let subscriptions)? = data["subscriptions"],
              case .object(let subscription)? = subscriptions.first else { Issue.record("Missing subscription result"); return }
        #expect(subscription["marketSettings"] == .array(["APP_STORE", "APPLE_BUSINESS", "FUTURE_MARKET"]))
        #expect(subscription["multiSeatStatus"] == "FUTURE_STATUS")
        #expect(transport.requests.count == 5 && transport.requests.allSatisfy { $0.method == "GET" })
    }
}
