import ArgumentParser
import PellarASC
import PellarCLI
import PellarCore
import Foundation
import Testing

// MARK: - Local capture harness

private struct CLIResult {
    var exitCode: Int32
    var stdout: [String]
    var stderr: [String]

    var stdoutText: String { stdout.joined(separator: "\n") }
    var stderrText: String { stderr.joined(separator: "\n") }

    func decodedEnvelope() throws -> Envelope {
        try JSONDecoder().decode(Envelope.self, from: Data(stdoutText.utf8))
    }
}

private func runRelease(_ arguments: [String]) async -> CLIResult {
    let out = OutputLines()
    let err = OutputLines()
    let exitCode = await CLIRunner.run(
        root: PellarCommand.self,
        toolName: "pellar",
        arguments: arguments,
        channels: OutputChannels(out: { out.append($0) }, err: { err.append($0) })
    )
    return CLIResult(exitCode: exitCode, stdout: out.lines, stderr: err.lines)
}

private func runReports(_ arguments: [String]) async -> CLIResult {
    let out = OutputLines()
    let err = OutputLines()
    let exitCode = await CLIRunner.run(
        root: PellarCommand.self,
        toolName: "pellar",
        arguments: ["reports"] + arguments,
        channels: OutputChannels(out: { out.append($0) }, err: { err.append($0) })
    )
    return CLIResult(exitCode: exitCode, stdout: out.lines, stderr: err.lines)
}

// MARK: - Option values that spell global flags

@Suite("Value-taking option collisions")
struct ValueOptionCollisionTests {
    @Test("--key-id --version is a usage error, not a version success")
    func keyIdSwallowsVersion() async {
        let result = await runRelease(["doctor", "--key-id", "--version", "--json"])
        #expect(result.exitCode == 64)
        #expect(!result.stdoutText.contains("\"version\""))
        let envelope = try? result.decodedEnvelope()
        #expect(envelope?.error?.code == "usage_error")
    }

    @Test("--key-id --help is not a help short-circuit either")
    func keyIdSwallowsHelp() async {
        let result = await runRelease(["doctor", "--key-id", "--help", "--json"])
        #expect(result.exitCode == 64)
        #expect((try? result.decodedEnvelope())?.error?.code == "usage_error")
    }

    @Test("a --json sitting in a value slot does not switch the mode")
    func jsonInValueSlot() async {
        let result = await runRelease(["doctor", "--cursor", "--json"])
        // Human mode: whatever the outcome, stdout must not carry an envelope.
        #expect(!result.stdoutText.contains("\"contractVersion\""))
    }

    @Test("the =value form keeps global flags after it working")
    func equalsFormStillScans() async throws {
        let result = await ASCOverrides.$environment.withValue([:]) {
            await runRelease(["doctor", "--key-id=SOMEKEY", "--json"])
        }
        let envelope = try result.decodedEnvelope()
        #expect(envelope.command == "pellar doctor")
        #expect(envelope.error?.code == "configuration_error")
    }

    @Test("--version before a value-taking option still short-circuits (explicit promise)")
    func versionFirstStillWins() async {
        let result = await runRelease(["--version", "--key-id", "X"])
        #expect(result.exitCode == 0)
        #expect(result.stdoutText.contains(ContractInfo.version))
    }

    @Test("registry lists exactly the value-taking options the commands declare")
    func registryContents() {
        #expect(
            KnownValueOptions.all == [
                "--key-kind", "--lane", "--plan-hash", "--predecessor-run-id", "--recover-run-id",
                "--target", "--kind", "--parent", "--description", "--treatment",
                "--icon-name", "--asc-profile", "--source-version-id", "--page-title",
                "--goal", "--section", "--release-enabled",
                "--issuer-id", "--new-name", "--key-id", "--private-key", "--limit", "--cursor", "--app", "--territory",
                "--request", "--report", "--instance", "--granularity", "--processing-date",
                "--manifest", "--requests", "--end", "--baseline-end", "--exposure-date", "--days", "--device", "--resume",
                "--chart", "--from", "--to", "--language", "--max-rating", "--min-home-rating", "--min-home-ratings",
                "--max-home-ratings", "--stale-days", "--new-days", "--new-ratings", "--min-rise", "--max-ratings", "--rows",
                "--pair", "--min-low", "--min-ratings", "--period", "--compare", "--depth", "--pages",
                "--reuse", "--max-strong", "--strong-ratings", "--min-demand", "--snapshot",
                "--history", "--term", "--competitor", "--country", "--ad-account", "--ads-directory",
                "--campaign", "--keyword", "--ad", "--creative", "--text", "--match", "--amount", "--currency", "--start",
                "--genre", "--month", "--week-start", "--acquisition", "--app-info", "--top",
                "--resume-policy", "--owner-approved", "--message", "--message-version", "--existing-submission", "--existing-item",
                "--input", "--spec", "--help-html", "--output", "--plan", "--journal", "--run-id", "--attempt-id",
                "--authorization", "--project-directory", "--workspace", "--project-path",
                "--parent-id", "--project", "--leaderboard-id", "--app-store-version-id", "--build-id", "--response",
                "--channel", "--stage", "--checkout", "--registry-directory",
                "--execution-path", "--max-wait-seconds", "--reviewed-archive-attempt",
                "--predecessor-plan", "--predecessor-journal", "--existing-build",
                "--build", "--topic", "--path", "--search", "--locale", "--display-type",
                "--file", "--expected-size", "--scheme", "--configuration", "--output-directory",
                "--product-name", "--team-id", "--marketing-version", "--bundle-identifier",
                "--beta-review", "--what-to-test", "--group", "--platform", "--metadata-authoring",
                "--app-store-submission", "--export-compliance", "--whats-new",
                "--device-type", "--name", "--category",
                "--library-id", "--reference-id", "--feature", "--placement-type", "--placement-group",
                "--asset-id", "--media-type", "--localization-id", "--reference", "--baseline",
                "--display-class", "--spec-id", "--action",
                "--page", "--experiment", "--state",
                "--review-version", "--image", "--video",
                "--remove", "--witness-localization-id", "--witness-feature", "--witness-baseline", "--prepared",
                "--asset", "--delete-asset", "--copy-forward-from", "--profile", "--key", "--answer",
                "--scenario", "--resource", "--method", "--integration", "--verification", "--offset", "--access", "--verification-stage", "--version-id", "--runtime-bindings", "--authorization-output",
            ]
        )
    }
}

// MARK: - Runner-derived OpsError attribution

private struct ThrowingLeafCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "leaf")

    @OptionGroup var global: GlobalOptions

    func run() throws {
        // Deliberately no `command:` — attribution is the runner's job.
        throw OpsError(code: .remoteStateError, message: "leaf failed")
    }
}

private struct AttributionGroupCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "group",
        subcommands: [ThrowingLeafCommand.self]
    )

    @OptionGroup var global: GlobalOptions
}

private struct AttributionRoot: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "attr-tool",
        subcommands: [AttributionGroupCommand.self]
    )

    @OptionGroup var global: GlobalOptions
}

@Suite("OpsError attribution derived by the runner")
struct OpsErrorAttributionTests {
    @Test("an OpsError thrown without command is attributed to the deepest resolved subcommand")
    func runnerDerivesCommand() async throws {
        let out = OutputLines()
        let err = OutputLines()
        let exitCode = await CLIRunner.run(
            root: AttributionRoot.self,
            toolName: "attr-tool",
            arguments: ["group", "leaf", "--json"],
            channels: OutputChannels(out: { out.append($0) }, err: { err.append($0) })
        )
        #expect(exitCode == 80)
        let envelope = try JSONDecoder().decode(
            Envelope.self,
            from: Data(out.lines.joined().utf8)
        )
        #expect(envelope.command == "attr-tool group leaf")
        #expect(envelope.error?.code == "remote_state_error")
    }

    @Test("real command: doctor's configuration failure is attributed without self-reporting")
    func doctorAttribution() async throws {
        let result = await ASCOverrides.$environment.withValue([:]) {
            await runRelease(["--json", "doctor"])
        }
        let envelope = try result.decodedEnvelope()
        #expect(envelope.command == "pellar doctor")
    }
}

// MARK: - Secret redaction end to end

private struct LeakyCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "leaky")

    @OptionGroup var global: GlobalOptions

    func run() throws {
        let context = OpsContext.current
        context.secretVault.register("registered-secret-material")
        context.channels.out("out says registered-secret-material")
        context.channels.err("err says registered-secret-material")
    }
}

private struct LeakyRoot: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "leaky-tool",
        subcommands: [LeakyCommand.self]
    )

    @OptionGroup var global: GlobalOptions
}

@Suite("Secret redaction wired through the runner")
struct RedactionEndToEndTests {
    @Test("secrets registered mid-run never reach either channel")
    func redactsBothChannels() async {
        let out = OutputLines()
        let err = OutputLines()
        _ = await CLIRunner.run(
            root: LeakyRoot.self,
            toolName: "leaky-tool",
            arguments: ["leaky"],
            channels: OutputChannels(out: { out.append($0) }, err: { err.append($0) })
        )
        #expect(out.lines == ["out says [REDACTED]"])
        #expect(err.lines == ["err says [REDACTED]"])
    }
}

// MARK: - Read commands over a fixture transport

@Suite("apps/builds/subscriptions/beta-groups read commands")
struct ReadCommandTests {
    private func appsBody(ids: [String], next: String? = nil) -> Data {
        let items = ids
            .map { #"{"type":"apps","id":"\#($0)","attributes":{"name":"App \#($0)","bundleId":"com.example.\#($0)","sku":"SKU\#($0)","primaryLocale":"en-US"}}"# }
            .joined(separator: ",")
        let links = next.map { #","links":{"next":"\#($0)"}"# } ?? ""
        return Data(#"{"data":[\#(items)]\#(links)}"#.utf8)
    }

    private func betaGroupsBody() -> Data {
        Data(#"{"data":[{"type":"betaGroups","id":"internal-auto","attributes":{"name":"Sample Internal","isInternalGroup":true,"hasAccessToAllBuilds":true}},{"type":"betaGroups","id":"external-manual","attributes":{"name":"Sample External","isInternalGroup":false,"hasAccessToAllBuilds":false}},{"type":"betaGroups","id":"external-unknown","attributes":{"name":"Future External","isInternalGroup":false}},{"type":"betaGroups","id":"external-conflict","attributes":{"name":"Conflicting External","isInternalGroup":false,"hasAccessToAllBuilds":true}},{"type":"betaGroups","id":"ambiguous","attributes":{"name":"Future Group","isInternalGroup":null,"hasAccessToAllBuilds":null}}]}"#.utf8)
    }

    @Test("apps list --json emits the contract data shape")
    func appsList() async throws {
        let transport = ScriptedTransport([
            ASCResponse(statusCode: 200, body: appsBody(ids: ["101"]))
        ])
        let result = await ASCOverrides.$transport.withValue(transport) {
            await runRelease(["apps", "list", "--json"])
        }
        #expect(result.exitCode == 0)
        let envelope = try result.decodedEnvelope()
        #expect(envelope.ok)
        #expect(envelope.command == "pellar apps list")
        #expect(
            envelope.data == .object([
                "items": .array([
                    .object([
                        "id": "101",
                        "name": "App 101",
                        "bundleId": "com.example.101",
                        "sku": "SKU101",
                        "primaryLocale": "en-US",
                    ])
                ]),
                "pagination": .object(["count": 1, "hasMore": false, "nextCursor": nil]),
            ])
        )
        #expect(result.stderr.isEmpty)
    }

    @Test("An unconfigured subscription stays visible and prices without availability do not imply a sale",
          arguments: [true, false])
    func subscriptionDraft(priced: Bool) async throws {
        let empty = #"{"data":[]}"#
        let prices = #"{"data":[{"type":"subscriptionPrices","id":"price","attributes":{"planType":"UPFRONT"},"relationships":{"subscriptionPricePoint":{"data":{"type":"subscriptionPricePoints","id":"point"}}}}]}"#
        let point = #"{"data":{"id":"point","type":"subscriptionPricePoints","attributes":{"customerPrice":"8.90"}}}"#
        let responses = [
            #"{"data":[{"type":"subscriptionGroups","id":"group"}]}"#,
            #"{"data":[{"type":"subscriptions","id":"sub","attributes":{"productId":"com.example.draft","state":"MISSING_METADATA"}}]}"#,
            empty,
        ] + (priced ? [prices, point] : [empty]) + [empty]
        for json in [true, false] {
            let wire = ScriptedTransport(responses.map { ASCResponse(statusCode: 200, body: Data($0.utf8)) })
            let result = await ASCOverrides.$transport.withValue(wire) {
                await runRelease(["subscriptions", "inspect", "--app", "101", "--territory", "HKG"] + (json ? ["--json"] : []))
            }
            #expect(result.exitCode == 0)
            #expect(wire.recordedRequests.map(\.method) == Array(repeating: "GET", count: responses.count))
            if json {
                guard case .object(let data)? = try result.decodedEnvelope().data,
                      case .array(let subs)? = data["subscriptions"],
                      case .object(let row)? = subs.first else {
                    Issue.record("Missing draft subscription")
                    return
                }
                #expect(row["plans"] == .array([]))
                let entry: JSONValue = ["id": "price", "pricePointId": "point", "customerPrice": "8.90",
                                        "planType": "UPFRONT", "preserved": .null, "startDate": .null]
                #expect(row["unmatchedPrices"] == .array(priced ? [entry] : []))
            } else {
                #expect(result.stdoutText.contains("com.example.draft"))
                #expect(result.stdoutText.contains(priced ? "no matching availability  HKG  8.90" : "no plan availability or prices"))
            }
        }
    }

    @Test("subscriptions inspect reports official plan availability for one territory")
    func subscriptionsInspect() async throws {
        let transport = ScriptedTransport([
            ASCResponse(statusCode: 200, body: Data(#"{"data":[{"type":"subscriptionGroups","id":"group-1","attributes":{"referenceName":"Sample Pro"}}]}"#.utf8)),
            ASCResponse(statusCode: 200, body: Data(#"{"data":[{"type":"subscriptions","id":"sub-1","attributes":{"name":"Individual Annual","productId":"com.example.annual","familySharable":false,"state":"READY_TO_SUBMIT","subscriptionPeriod":"ONE_YEAR","groupLevel":1}}]}"#.utf8)),
            ASCResponse(statusCode: 200, body: Data(#"{"data":[{"type":"subscriptionIntroductoryOffers","id":"intro-hkg","attributes":{"duration":"ONE_MONTH","numberOfPeriods":1,"offerMode":"FREE_TRIAL","targetSubscriptionPlanType":"UPFRONT","startDate":"2026-04-10","endDate":null}}]}"#.utf8)),
            ASCResponse(statusCode: 200, body: Data(#"{"data":[{"type":"subscriptionPrices","id":"price-upfront","attributes":{"startDate":null,"preserved":false,"planType":"UPFRONT"},"relationships":{"territory":{"data":{"type":"territories","id":"HKG"}},"subscriptionPricePoint":{"data":{"type":"subscriptionPricePoints","id":"point-upfront"}}}},{"type":"subscriptionPrices","id":"price-monthly","attributes":{"startDate":"2026-08-01","preserved":false,"planType":"MONTHLY"},"relationships":{"territory":{"data":{"type":"territories","id":"HKG"}},"subscriptionPricePoint":{"data":{"type":"subscriptionPricePoints","id":"point-monthly"}}}}]}"#.utf8)),
            ASCResponse(statusCode: 200, body: Data(#"{"data":{"type":"subscriptionPricePoints","id":"point-monthly","attributes":{"customerPrice":"18.00","proceeds":"12.60","proceedsYear2":"15.30"}}}"#.utf8)),
            ASCResponse(statusCode: 200, body: Data(#"{"data":{"type":"subscriptionPricePoints","id":"point-upfront","attributes":{"customerPrice":"148.00","proceeds":"103.60","proceedsYear2":"125.80"}}}"#.utf8)),
            ASCResponse(statusCode: 200, body: Data(#"{"data":[{"type":"subscriptionPlanAvailabilities","id":"upfront-1","attributes":{"availableInNewTerritories":true,"planType":"UPFRONT"}},{"type":"subscriptionPlanAvailabilities","id":"monthly-1","attributes":{"availableInNewTerritories":false,"planType":"MONTHLY"}}]}"#.utf8)),
            ASCResponse(statusCode: 200, body: Data(#"{"data":[{"type":"territories","id":"HKG","attributes":{"currency":"HKD"}}]}"#.utf8)),
            ASCResponse(statusCode: 200, body: Data(#"{"data":[{"type":"territories","id":"USA","attributes":{"currency":"USD"}}]}"#.utf8)),
        ])

        let result = await ASCOverrides.$transport.withValue(transport) {
            await runRelease([
                "subscriptions", "inspect", "--app", "101", "--territory", "HKG", "--json",
            ])
        }

        #expect(result.exitCode == 0)
        let envelope = try result.decodedEnvelope()
        #expect(envelope.command == "pellar subscriptions inspect")
        guard case .object(let data)? = envelope.data,
              case .array(let subscriptions)? = data["subscriptions"],
              case .object(let subscription)? = subscriptions.first,
              case .array(let introductoryOffers)? = subscription["introductoryOffers"],
              case .array(let plans)? = subscription["plans"]
        else {
            Issue.record("expected subscription inspection payload")
            return
        }
        #expect(data["territory"] == "HKG")
        #expect(subscription["unmatchedPrices"] == .array([]))
        #expect(subscription["productId"] == "com.example.annual")
        #expect(introductoryOffers == [.object([
            "id": "intro-hkg",
            "attributes": .object([
                "duration": "ONE_MONTH", "numberOfPeriods": 1,
                "offerMode": "FREE_TRIAL", "targetSubscriptionPlanType": "UPFRONT",
                "startDate": "2026-04-10", "endDate": nil,
            ]),
            "relationships": nil,
        ])])
        #expect(plans[0] == .object([
            "id": "upfront-1", "planType": "UPFRONT",
            "availableInTerritory": true, "availableInNewTerritories": true,
            "currency": "HKD",
            "prices": .array([.object([
                "id": "price-upfront", "startDate": nil, "preserved": false,
                "pricePointId": "point-upfront", "customerPrice": "148.00",
                "isEffectiveNow": true,
            ])]),
        ]))
        #expect(plans[1] == .object([
            "id": "monthly-1", "planType": "MONTHLY",
            "availableInTerritory": false, "availableInNewTerritories": false,
            "currency": nil,
            "prices": .array([.object([
                "id": "price-monthly", "startDate": "2026-08-01", "preserved": false,
                "pricePointId": "point-monthly", "customerPrice": "18.00",
                "isEffectiveNow": true,
            ])]),
        ]))
        #expect(transport.recordedRequests.map(\.method) == Array(repeating: "GET", count: 9))
        #expect(transport.recordedRequests[2].path == "/v1/subscriptions/sub-1/introductoryOffers")
        #expect(transport.recordedRequests[2].query["filter[territory]"] == "HKG")
        #expect(transport.recordedRequests[3].path == "/v1/subscriptions/sub-1/prices")
        #expect(transport.recordedRequests[3].query["filter[territory]"] == "HKG")
        #expect(transport.recordedRequests[3].query["include"] == "subscriptionPricePoint,territory")
    }

    @Test("beta-groups list exposes exact IDs and fail-closed derived plan semantics")
    func betaGroupsList() async throws {
        let transport = ScriptedTransport([
            ASCResponse(statusCode: 200, body: betaGroupsBody())
        ])
        let result = await ASCOverrides.$transport.withValue(transport) {
            await runRelease([
                "beta-groups", "list", "--app", "101", "--cursor", "resume-token",
                "--json",
            ])
        }
        #expect(result.exitCode == 0)
        let envelope = try result.decodedEnvelope()
        #expect(envelope.command == "pellar beta-groups list")
        guard case .object(let data)? = envelope.data,
              case .array(let items)? = data["items"]
        else {
            Issue.record("expected beta group list payload")
            return
        }
        #expect(items.count == 5)
        #expect(items[0] == .object([
            "id": "internal-auto", "appId": "101", "appScopeEvidence": "request_path",
            "name": "Sample Internal",
            "configuration": .object(["name": "Sample Internal", "isInternalGroup": true, "hasAccessToAllBuilds": true, "publicLinkEnabled": nil, "publicLinkLimitEnabled": nil, "publicLinkLimit": nil]),
            "publicLink": nil,
            "isInternalGroup": true, "hasAccessToAllBuilds": true,
            "audience": "internal", "distribution": "automatic",
            "planEligibility": "eligible", "planBlocker": nil,
        ]))
        #expect(items[1] == .object([
            "id": "external-manual", "appId": "101", "appScopeEvidence": "request_path",
            "name": "Sample External",
            "configuration": .object(["name": "Sample External", "isInternalGroup": false, "hasAccessToAllBuilds": false, "publicLinkEnabled": nil, "publicLinkLimitEnabled": nil, "publicLinkLimit": nil]),
            "publicLink": nil,
            "isInternalGroup": false, "hasAccessToAllBuilds": false,
            "audience": "external", "distribution": "manual",
            "planEligibility": "eligible", "planBlocker": nil,
        ]))
        #expect(items[2] == .object([
            "id": "external-unknown", "appId": "101", "appScopeEvidence": "request_path",
            "name": "Future External",
            "configuration": .object(["name": "Future External", "isInternalGroup": false, "hasAccessToAllBuilds": nil, "publicLinkEnabled": nil, "publicLinkLimitEnabled": nil, "publicLinkLimit": nil]),
            "publicLink": nil,
            "isInternalGroup": false, "hasAccessToAllBuilds": nil,
            "audience": "external", "distribution": "manual",
            "planEligibility": "eligible", "planBlocker": nil,
        ]))
        #expect(items[3] == .object([
            "id": "external-conflict", "appId": "101", "appScopeEvidence": "request_path",
            "name": "Conflicting External",
            "configuration": .object(["name": "Conflicting External", "isInternalGroup": false, "hasAccessToAllBuilds": true, "publicLinkEnabled": nil, "publicLinkLimitEnabled": nil, "publicLinkLimit": nil]),
            "publicLink": nil,
            "isInternalGroup": false, "hasAccessToAllBuilds": true,
            "audience": "external", "distribution": nil,
            "planEligibility": "unknown",
            "planBlocker": "ambiguous_official_group_attributes",
        ]))
        #expect(items[4] == .object([
            "id": "ambiguous", "appId": "101", "appScopeEvidence": "request_path",
            "name": "Future Group",
            "configuration": .object(["name": "Future Group", "isInternalGroup": nil, "hasAccessToAllBuilds": nil, "publicLinkEnabled": nil, "publicLinkLimitEnabled": nil, "publicLinkLimit": nil]),
            "publicLink": nil,
            "isInternalGroup": nil, "hasAccessToAllBuilds": nil,
            "audience": nil, "distribution": nil,
            "planEligibility": "unknown",
            "planBlocker": "ambiguous_official_group_attributes",
        ]))
        #expect(data["pagination"] == .object([
            "count": 5, "hasMore": false, "nextCursor": nil,
        ]))
        #expect(transport.recordedRequests.count == 1)
        #expect(transport.recordedRequests[0].query["cursor"] == "resume-token")
    }

    @Test("beta-groups list rejects duplicate remote IDs")
    func betaGroupsListRejectsDuplicates() async throws {
        let body = #"{"data":[{"type":"betaGroups","id":"same","attributes":{"name":"A","isInternalGroup":true,"hasAccessToAllBuilds":false}},{"type":"betaGroups","id":"same","attributes":{"name":"B","isInternalGroup":true,"hasAccessToAllBuilds":false}}]}"#
        let transport = ScriptedTransport([
            ASCResponse(statusCode: 200, body: Data(body.utf8))
        ])
        let result = await ASCOverrides.$transport.withValue(transport) {
            await runRelease(["beta-groups", "list", "--app", "101", "--json"])
        }
        #expect(result.exitCode == 80)
        #expect((try result.decodedEnvelope()).error?.code == "remote_state_error")
    }

    @Test("beta-groups list rejects a contradictory app relationship")
    func betaGroupsListRejectsAppMismatch() async throws {
        let body = #"{"data":[{"type":"betaGroups","id":"wrong-app","attributes":{"name":"Wrong","isInternalGroup":true,"hasAccessToAllBuilds":false},"relationships":{"app":{"data":{"type":"apps","id":"different-app"}}}}]}"#
        let transport = ScriptedTransport([
            ASCResponse(statusCode: 200, body: Data(body.utf8))
        ])
        let result = await ASCOverrides.$transport.withValue(transport) {
            await runRelease(["beta-groups", "list", "--app", "101", "--json"])
        }
        #expect(result.exitCode == 80)
        #expect((try result.decodedEnvelope()).error?.code == "remote_state_error")
    }

    @Test("beta-groups show preserves official app relationship and group flags")
    func betaGroupsShow() async throws {
        let body = #"{"data":{"type":"betaGroups","id":"manual","attributes":{"name":"Manual Internal","isInternalGroup":true,"hasAccessToAllBuilds":false},"relationships":{"app":{"data":{"type":"apps","id":"101"}}}}}"#
        let transport = ScriptedTransport([
            ASCResponse(statusCode: 200, body: Data(body.utf8))
        ])
        let result = await ASCOverrides.$transport.withValue(transport) {
            await runRelease(["beta-groups", "show", "manual", "--app", "101", "--json"])
        }
        let envelope = try result.decodedEnvelope()
        #expect(envelope.command == "pellar beta-groups show")
        #expect(envelope.data == .object([
            "betaGroup": .object([
                "id": "manual", "appId": "101",
                "appScopeEvidence": "response_relationship", "name": "Manual Internal",
                "configuration": .object(["name": "Manual Internal", "isInternalGroup": true, "hasAccessToAllBuilds": false, "publicLinkEnabled": nil, "publicLinkLimitEnabled": nil, "publicLinkLimit": nil]),
                "publicLink": nil,
                "isInternalGroup": true, "hasAccessToAllBuilds": false,
                "audience": "internal", "distribution": "manual",
                "planEligibility": "unsupported",
                "planBlocker": "unsupported_internal_manual_assignment",
            ])
        ]))
    }

    @Test("beta-groups show rejects a group linked to another app")
    func betaGroupsShowRejectsAppMismatch() async throws {
        let body = #"{"data":{"type":"betaGroups","id":"manual","attributes":{"name":"Manual Internal","isInternalGroup":true,"hasAccessToAllBuilds":false},"relationships":{"app":{"data":{"type":"apps","id":"different-app"}}}}}"#
        let transport = ScriptedTransport([
            ASCResponse(statusCode: 200, body: Data(body.utf8))
        ])
        let result = await ASCOverrides.$transport.withValue(transport) {
            await runRelease(["beta-groups", "show", "manual", "--app", "101", "--json"])
        }
        #expect(result.exitCode == 80)
        #expect((try result.decodedEnvelope()).error?.code == "remote_state_error")
    }

    @Test("beta-groups show rejects a mismatched response identity")
    func betaGroupsShowRejectsIDMismatch() async throws {
        let body = #"{"data":{"type":"betaGroups","id":"different-group","attributes":{"name":"Manual Internal","isInternalGroup":true,"hasAccessToAllBuilds":false},"relationships":{"app":{"data":{"type":"apps","id":"101"}}}}}"#
        let transport = ScriptedTransport([
            ASCResponse(statusCode: 200, body: Data(body.utf8))
        ])
        let result = await ASCOverrides.$transport.withValue(transport) {
            await runRelease(["beta-groups", "show", "manual", "--app", "101", "--json"])
        }
        #expect(result.exitCode == 80)
        #expect((try result.decodedEnvelope()).error?.code == "remote_state_error")
    }

    @Test("beta-groups show requires expected app identity")
    func betaGroupsShowRequiresApp() async throws {
        let result = await runRelease(["beta-groups", "show", "manual", "--json"])
        #expect(result.exitCode == 64)
        #expect((try result.decodedEnvelope()).error?.code == "usage_error")
    }

    @Test("builds status --json reports null semantics for an unknown processing state")
    func buildsStatusUnknownState() async throws {
        let body = #"{"data":{"type":"builds","id":"b7","attributes":{"version":"7","processingState":"BRAND_NEW_STATE","uploadedDate":"2026-08-01T00:00:00-07:00","expired":false,"minOsVersion":"16.0"}}}"#
        let transport = ScriptedTransport([ASCResponse(statusCode: 200, body: Data(body.utf8))])
        let result = await ASCOverrides.$transport.withValue(transport) {
            await runRelease(["builds", "status", "b7", "--json"])
        }
        let envelope = try result.decodedEnvelope()
        #expect(
            envelope.data == .object([
                "id": "b7",
                "processingState": "BRAND_NEW_STATE",
                "isTerminal": nil,
                "isValid": nil,
            ])
        )
    }

    @Test("builds status --json reports terminal semantics for VALID")
    func buildsStatusValid() async throws {
        let body = #"{"data":{"type":"builds","id":"b8","attributes":{"version":"8","processingState":"VALID","uploadedDate":"2026-08-01T00:00:00-07:00","expired":false,"minOsVersion":"16.0"}}}"#
        let transport = ScriptedTransport([ASCResponse(statusCode: 200, body: Data(body.utf8))])
        let result = await ASCOverrides.$transport.withValue(transport) {
            await runRelease(["builds", "status", "b8", "--json"])
        }
        let envelope = try result.decodedEnvelope()
        #expect(
            envelope.data == .object([
                "id": "b8",
                "processingState": "VALID",
                "isTerminal": true,
                "isValid": true,
            ])
        )
    }

    @Test("a 429 from Apple surfaces as rate_limited with retry evidence, exit 79")
    func rateLimitSurfaces() async throws {
        let transport = ScriptedTransport([
            ASCResponse(statusCode: 429, headers: ["retry-after": "30"])
        ])
        let result = await ASCOverrides.$transport.withValue(transport) {
            await runRelease(["builds", "list", "--json"])
        }
        #expect(result.exitCode == 79)
        let envelope = try result.decodedEnvelope()
        #expect(envelope.command == "pellar builds list")
        #expect(envelope.error?.code == "rate_limited")
        guard case .object(let details)? = envelope.error?.details else {
            Issue.record("expected details, got \(String(describing: envelope.error))")
            return
        }
        #expect(details["retryAfterSeconds"] == .int(30))
        #expect(details["httpStatus"] == .int(429))
    }

    @Test("apps show is not available on pellar reports")
    func appsNotOnReports() async {
        let result = await runReports(["apps", "list", "--json"])
        #expect(result.exitCode == 64)
    }

    @Test("beta-groups is not available on pellar reports")
    func betaGroupsNotOnReports() async {
        let result = await runReports(["beta-groups", "list", "--app", "101", "--json"])
        #expect(result.exitCode == 64)
    }

    @Test("--limit 0 is rejected as a usage error")
    func limitValidation() async {
        let result = await ASCOverrides.$environment.withValue([:]) {
            await runRelease(["apps", "list", "--limit", "0", "--json"])
        }
        #expect(result.exitCode == 64)
    }

    @Test("--limit Int.max is a usage_error envelope, not a trap")
    func limitIntMaxRejected() async throws {
        let result = await ASCOverrides.$environment.withValue([:]) {
            await runRelease(["apps", "list", "--limit", "9223372036854775807", "--json"])
        }
        #expect(result.exitCode == 64)
        let envelope = try result.decodedEnvelope()
        #expect(!envelope.ok)
        #expect(envelope.error?.code == "usage_error")
        #expect(envelope.command == "pellar apps list")
    }

    @Test("--limit just above the documented cap is rejected, the cap itself is accepted")
    func limitCapBoundary() async throws {
        let overCap = await ASCOverrides.$environment.withValue([:]) {
            await runRelease(["apps", "list", "--limit", "\(PagingOptions.maxLimit + 1)", "--json"])
        }
        #expect(overCap.exitCode == 64)
        #expect((try? overCap.decodedEnvelope())?.error?.code == "usage_error")

        // At the cap the command runs normally (fixture transport, no creds).
        let transport = ScriptedTransport([
            ASCResponse(statusCode: 200, body: appsBody(ids: ["1"]))
        ])
        let atCap = await ASCOverrides.$transport.withValue(transport) {
            await runRelease(["apps", "list", "--limit", "\(PagingOptions.maxLimit)", "--json"])
        }
        #expect(atCap.exitCode == 0)
        #expect((try? atCap.decodedEnvelope())?.ok == true)
    }
}

// MARK: - Help/usage goldens: -h and pellar reports

@Suite("Help goldens for -h and pellar reports")
struct HelpGoldenTests {
    @Test("-h and --help render identical output")
    func shortHelpMatchesLong() async {
        let short = await runRelease(["-h"])
        let long = await runRelease(["--help"])
        #expect(short.exitCode == 0)
        #expect(short.stdout == long.stdout)
    }

    @Test("-h after a subcommand renders that subcommand's help")
    func shortHelpOnSubcommand() async {
        let result = await runRelease(["version", "-h"])
        #expect(result.exitCode == 0)
        #expect(result.stdoutText.contains("USAGE: pellar version"))
    }

    @Test("pellar reports root help lists exactly its own surface")
    func reportsRootHelp() async {
        let result = await runReports(["--help"])
        #expect(result.exitCode == 0)
        #expect(result.stdoutText.contains("USAGE: pellar reports"))
        #expect(result.stdoutText.contains("list"))
        #expect(result.stdoutText.contains("doctor"))
        #expect(result.stdoutText.contains("requests"))
        #expect(result.stdoutText.contains("download"))
        #expect(result.stdoutText.contains("instances"))
        #expect(result.stdoutText.contains("segments"))
        // The release-only command tree must not leak into reports.
        #expect(!result.stdoutText.contains("builds"))
        #expect(result.stderr.isEmpty)
    }

    @Test("pellar reports usage error output names the reports subtree")
    func reportsUsageGolden() async {
        let result = await runReports(["frobnicate"])
        #expect(result.exitCode == 64)
        #expect(result.stdout.isEmpty)
        #expect(result.stderrText.contains("pellar reports"))
        #expect(result.stderrText.contains("Usage: pellar reports"))
    }

    @Test("pellar root help lists the ASC command tree")
    func releaseRootHelp() async {
        let result = await runRelease(["--help"])
        #expect(result.stdoutText.contains("apps"))
        #expect(result.stdoutText.contains("builds"))
        #expect(result.stdoutText.contains("beta-groups"))
        #expect(result.stdoutText.contains("doctor"))
    }
}

/// The only tests that check each `feedback` subcommand sends the request it should:
/// endpoint, paging and sort.
@Suite("feedback commands request the right resource")
struct FeedbackCommandWiringTests {
    private func run(
        _ arguments: [String],
        body: Data
    ) async -> (result: CLIResult, requests: [ASCRequest]) {
        let transport = ScriptedTransport([ASCResponse(statusCode: 200, body: body)])
        let result = await ASCOverrides.$transport.withValue(transport) {
            await runRelease(arguments)
        }
        return (result, transport.recordedRequests)
    }

    @Test(
        "each subcommand hits its own endpoint, newest first",
        arguments: [
            ("screenshots", "/v1/apps/101/betaFeedbackScreenshotSubmissions"),
            ("crashes", "/v1/apps/101/betaFeedbackCrashSubmissions"),
            ("reviews", "/v1/apps/101/customerReviews"),
        ]
    )
    func endpointPerSubcommand(subcommand: String, path: String) async throws {
        let (result, requests) = await run(
            ["feedback", subcommand, "--app", "101", "--json"],
            body: Data(#"{"data":[]}"#.utf8)
        )
        #expect(result.exitCode == 0)
        #expect(requests.count == 1)
        #expect(requests.first?.method == "GET")
        #expect(requests.first?.path == path)
        #expect(requests.first?.query["sort"] == "-createdDate")
        #expect(try result.decodedEnvelope().command == "pellar feedback \(subcommand)")
    }

    /// Paging is passed through by hand in each command, so every one is checked.
    @Test(
        "--limit and --cursor reach the request",
        arguments: ["screenshots", "crashes", "reviews"]
    )
    func pagingReachesTheRequest(subcommand: String) async {
        let (result, requests) = await run(
            ["feedback", subcommand, "--app", "101", "--limit", "7", "--cursor", "abc", "--json"],
            body: Data(#"{"data":[]}"#.utf8)
        )
        #expect(result.exitCode == 0)
        #expect(requests.first?.query["limit"] == "7")
        #expect(requests.first?.query["cursor"] == "abc")
    }

    @Test("Apple's attributes reach the envelope verbatim")
    func attributesReachTheEnvelope() async throws {
        let (result, _) = await run(
            ["feedback", "screenshots", "--app", "101", "--json"],
            body: Data(#"{"data":[{"type":"betaFeedbackScreenshotSubmissions","id":"f-1","attributes":{"comment":"x","fieldAddedLater":7}}]}"#.utf8)
        )
        #expect(
            try result.decodedEnvelope().data == .object([
                "items": .array([
                    .object([
                        "id": "f-1",
                        "attributes": .object(["comment": "x", "fieldAddedLater": 7]),
                        "relationships": .object([:]),
                    ])
                ]),
                "pagination": .object(["count": 1, "hasMore": false, "nextCursor": nil]),
            ])
        )
    }

    @Test("a review carries its attributes and no relationships key")
    func reviewEnvelopeShape() async throws {
        let (result, _) = await run(
            ["feedback", "reviews", "--app", "101", "--json"],
            body: Data(#"{"data":[{"type":"customerReviews","id":"r-1","attributes":{"rating":3,"title":"t","fieldAddedLater":"x"}}]}"#.utf8)
        )
        #expect(
            try result.decodedEnvelope().data == .object([
                "items": .array([
                    .object([
                        "id": "r-1",
                        "attributes": .object(["rating": 3, "title": "t", "fieldAddedLater": "x"]),
                    ])
                ]),
                "pagination": .object(["count": 1, "hasMore": false, "nextCursor": nil]),
            ])
        )
    }
}
