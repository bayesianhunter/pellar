import ArgumentParser
import PellarCore
import Foundation
import Testing

@testable import PellarCLI

/// Renaming or dropping a command the guide names must fail here, not ship a stale guide.
@Suite("operational guide stays true to the command surface")
struct GuideCommandTests {
    /// Every `<command> <subcommand>` path registered under `pellar`.
    private var registeredPaths: Set<String> {
        var paths: Set<String> = []
        for group in PellarCommand.configuration.subcommands {
            let groupName = group.configuration.commandName ?? "\(group)"
            paths.insert(groupName)
            for leaf in group.configuration.subcommands {
                paths.insert("\(groupName) \(leaf.configuration.commandName ?? "\(leaf)")")
            }
        }
        return paths
    }

    private final class Sink: @unchecked Sendable {
        private let lock = NSLock()
        private var lines: [String] = []
        func append(_ line: String) { lock.lock(); lines.append(line); lock.unlock() }
        var last: String? { lock.lock(); defer { lock.unlock() }; return lines.last }
    }

    /// Goes through the real entry point rather than calling `run()` directly,
    /// so the test breaks if `guide` stops being reachable as a subcommand.
    private func commandData(_ arguments: [String] = ["guide"]) async throws -> [String: Any] {
        let out = Sink()
        let exit = await CLIRunner.run(
            root: PellarCommand.self,
            toolName: "pellar",
            arguments: arguments + ["--json"],
            channels: OutputChannels(out: { out.append($0) }, err: { _ in })
        )
        #expect(exit == 0)
        let line = try #require(out.last)
        let object = try #require(
            try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
        )
        return try #require(object["data"] as? [String: Any])
    }

    @Test("every command the guide points at is actually registered")
    func guideNamesOnlyRealCommands() async throws {
        let data = try await commandData()
        let reads = try #require(data["reads"] as? [[String: Any]])
        #expect(!reads.isEmpty)
        for entry in reads {
            let key = try #require(entry["key"] as? String)
            #expect(
                registeredPaths.contains(key),
                "guide advertises `\(key)`, which is not a registered subcommand"
            )
        }
    }

    @Test("both acquisition routes lead from verified downloads to a resumable comparison", arguments: ["aso", "reports"])
    func acquisition(_ topic: String) async throws {
        let data = try await commandData(["guide", "--topic", topic])
        let reads = try #require(data["reads"] as? [[String: Any]])
        let paths = reads.compactMap { $0["key"] as? String }
        #expect(paths.contains("reports download") && paths.contains("reports acquisition"))
        let steps = try #require(data["steps"] as? [String]).joined(separator: " ")
        #expect(steps.contains("reports acquisition"))
        if topic == "aso" {
            #expect(Set(["profiles list", "init", "doctor", "aso setup", "aso accounts", "aso observe", "aso popularity", "aso listing", "aso competition", "aso assess"]).isSubset(of: paths))
            #expect(steps.contains("aso assess") && steps.contains("aso observe") && steps.contains("aso setup") && steps.contains("aso listing") && steps.contains("not_queried"))
            #expect(steps.contains("init --goal apple-ads") && steps.contains("doctor --goal apple-ads"))
            #expect(steps.contains("--exposure-date") && steps.contains("continuations.compare"))
            #expect(steps.contains("--requests") && steps.contains("noRowsBasis") && steps.contains("comparableDays"))
        }
    }

    @Test("App Store release guidance routes mainland checks to the availability website handoffs")
    func mainlandReleaseRouting() async throws {
        let release = try await commandData(["guide", "--topic", "app-store"])
        let reads = try #require(release["reads"] as? [[String: Any]])
        #expect(reads.contains { $0["key"] as? String == "apps availability-preflight" })
        let releaseSteps = try #require(release["steps"] as? [String]).joined(separator: "\n")
        #expect(releaseSteps.contains("--territory CHN"))
        let availability = try await commandData(["guide", "--topic", "availability"])
        let steps = try #require(availability["steps"] as? [String]).joined(separator: "\n")
        for text in ["AI-Generated or Synthetic Content", "Security Assessment", "not_verified_by_public_api", "App Compliance", "Active"] {
            #expect(steps.contains(text))
        }
    }

    @Test("beta group guidance protects hand-written inputs before the first draft or patch")
    func betaGroupPrivateInputs() async throws {
        let guide = try await commandData(["guide", "--topic", "beta-groups"])
        let steps = try #require(guide["steps"] as? [String])
        let storage = try #require(steps.firstIndex { $0.contains("0700") && $0.contains("0600") })
        #expect(steps[storage].contains("umask 077"))
        for file in ["draft.json", "patch.json", "grant.json"] {
            #expect(steps[storage].contains(file))
            #expect(!steps[..<storage].contains { $0.contains(file) })
        }
    }

    @Test("group setup asks the owner for unresolved settings before drafting automatic access")
    func unresolvedGroupChoices() async throws {
        let guide = try await commandData(["guide", "--topic", "beta-groups"])
        let steps = try #require(guide["steps"] as? [String])
        let draft = try #require(steps.firstIndex { $0.contains("hasAccessToAllBuilds") })
        let setup = try #require(steps[..<draft].first { $0.contains("beta-groups setup") })
        #expect(setup.contains("ask the owner") && setup.contains("unresolved"))
        #expect(setup.contains("names") && setup.contains("audience") && setup.contains("invitation-only") && setup.contains("public link"))
        #expect(setup.contains("automatic access to all existing and future builds"))
        #expect(setup.contains("decline") && setup.contains("leave the internal group uncreated"))
    }

    @Test("public link guidance preserves access, resolves the limit and rechecks consent after a change")
    func betaGroupPublicLinkChoices() async throws {
        let guide = try await commandData(["guide", "--topic", "beta-groups"])
        let steps = try #require(guide["steps"] as? [String])
        #expect(steps.contains { $0.contains("public link") && $0.contains("ask only") &&
            $0.contains("1–10000") && $0.contains("no group limit") })
        #expect(steps.contains { $0.contains("explicitly") && $0.contains("publicLinkEnabled=true") &&
            $0.contains("publicLinkLimitEnabled=false") && $0.contains("omit publicLinkLimit") })
        #expect(steps.contains { $0.contains("desired") && $0.contains("latest reply") &&
            $0.contains("new plan") && $0.contains("new run") && $0.contains("preview") && $0.contains("fresh confirmation") })
    }

    @Test("the public beta group example seals a create plan and previews the same exposure for consent")
    func publicBetaGroupCreation() async throws {
        let guide = try await commandData(["guide", "--topic", "beta-groups"])
        let steps = try #require(guide["steps"] as? [String])
        let example = try #require(steps.first { $0.contains("\"publicLinkEnabled\"") })
        let json = try #require(example.firstMatch(of: /\{.*\}/)?.output)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let draft = root.appendingPathComponent("draft.json"), plan = root.appendingPathComponent("plan.json")
        let create = ["beta-groups", "plan", "create", "--input", draft.path, "--output", plan.path]
        try Data(json.utf8).write(to: draft)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: draft.path)
        let output = OutputLines()
        let exit = await CLIRunner.run(root: PellarCommand.self, toolName: "pellar", arguments: create + ["--json"],
            channels: .init(out: output.append, err: { _ in }))
        let rejected = try output.envelope()
        #expect(exit != 0 && rejected.error?.message.contains("0600") == true)
        #expect(!FileManager.default.fileExists(atPath: plan.path))

        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: draft.path)
        let sealed = try await commandData(create)
        #expect(sealed["remoteWrites"] as? Bool == false)
        #expect(try BetaGroupFiles.plan(at: plan).draft.action == .create)
        let shown = try await commandData(["beta-groups", "plan", "show", "--plan", plan.path])
        let args = ["--plan", plan.path, "--journal", root.appendingPathComponent("journal").path]
        _ = try await commandData(["beta-groups", "run", "start"] + args)
        let template = try await commandData(["beta-groups", "plan", "authorization-template"] + args)
        #expect(template["requiresDirectConfirmation"] as? Bool == true)
        for preview in [sealed, shown, template] {
            let desired = try #require(preview["desired"] as? [String: Any])
            #expect(desired["name"] as? String == "Beta")
            #expect(desired["isInternalGroup"] as? Bool == false)
            #expect(desired["hasAccessToAllBuilds"] as? Bool == false)
            #expect(desired["publicLinkEnabled"] as? Bool == true)
            #expect(desired["publicLinkLimitEnabled"] as? Bool == true)
            #expect(desired["publicLinkLimit"] as? Int == 50)
        }
    }

    @Test("beta group input help covers new groups and prepared updates")
    func betaGroupDraftSources() async throws {
        let command = try await commandData(["commands", "--path", "beta-groups plan create"])
        let parameters = try #require(command["parameters"] as? [[String: Any]])
        let input = try #require(parameters.first { ($0["names"] as? [String])?.contains("--input") == true })
        let help = try #require(input["description"] as? String)
        #expect(help.contains("create draft") && help.contains("beta-groups prepare --output"))
    }

    @Test("setup guide explains Xcode package resolution with no-probe")
    func noProbeSetupExplainsXcodePackageResolution() async throws {
        let data = try await commandData(["guide", "--topic", "setup"])
        let steps = try #require(data["steps"] as? [String])
        #expect(steps.contains { $0.contains("--no-probe") && $0.contains("ASC and Sentry") && $0.contains("resolve Swift packages") })
    }

    @Test("the API guide distinguishes rate limits before intent, on the write and during readback")
    func apiRateLimits() async throws {
        let guide = try await commandData(["guide", "--topic", "api"])
        let steps = try #require(guide["steps"] as? [String])
        let limits = steps.filter { $0.contains("429") }
        #expect(limits.contains { $0.contains("preflight") && $0.contains("before intent") && $0.contains("awaiting_authorization") })
        #expect(limits.contains { $0.contains("After intent") && $0.contains("unknown") && $0.contains("Never resend") })
        #expect(limits.contains { $0.contains("readback") && $0.contains("2xx") && $0.contains("http_succeeded") })
        #expect(steps.contains { $0.contains("api run status") })
    }

    @Test("cold-start guide lookups resolve to the executable API route", .enabled(if: ProcessInfo.processInfo.environment["PELLAR_OPENAPI_SPEC_PATH"] != nil, "Requires the pinned external Apple schema"),
          arguments: [
            ("reports", "/v1/analyticsReportRequests", "exact_plan"),
            ("api", "/v1/customerReviewResponses", "exact_plan"),
            ("api", "/v1/appPriceSchedules", "exact_plan"),
            ("api", "/v1/inAppPurchaseOfferCodes", "exact_plan"),
            ("api", "/v1/subscriptionOfferCodes", "exact_plan"),
            ("api", "/v1/inAppPurchasePriceSchedules", "exact_plan"),
            ("api", "/v1/subscriptionPrices", "exact_plan"),
            ("api", "/v1/subscriptionPlanAvailabilities", "exact_plan"),
            ("api", "/v1/subscriptionIntroductoryOffers", "exact_plan"),
            ("api", "/v1/betaTesters", "native_workflow_required"),
            ("api", "/v1/userInvitations", "exact_plan"),
            ("api", "/v1/certificates", "exact_plan"),
            ("api", "/v1/subscriptionPromotionalOffers", "exact_plan"),
            ("api", "/v2/appAvailabilities", "exact_plan"),
            ("api", "/v1/subscriptionSubmissions", "exact_plan"),
          ])
    func followGuideLookup(topic: String, path: String, expectedRoute: String) async throws {
        let guide = try await commandData(["guide", "--topic", topic])
        let reads = try #require(guide["reads"] as? [[String: Any]])
        let arguments = try #require(reads.compactMap { $0["arguments"] as? [String] }
            .first { $0.contains(path) })
        let operation = try await commandData(arguments)
        #expect(operation["networkRequests"] as? Bool == false)
        #expect(operation["credentialAccess"] as? Bool == false)
        let coverage = try #require(operation["coverage"] as? [String: Any])
        let route = try #require(coverage["executionRoute"] as? [String: Any])
        #expect(coverage["method"] as? String == "POST")
        #expect(coverage["path"] as? String == path)
        #expect(route["kind"] as? String == expectedRoute)
        if path == "/v1/betaTesters" {
            #expect(coverage["integration"] as? String == "workflow_available")
            #expect(route["commands"] as? [String] == ["pellar api plan prepare"])
        } else if topic == "api", expectedRoute == "exact_plan", path != "/v1/customerReviewResponses" {
            #expect(coverage["integration"] as? String == "workflow_available")
        }
    }

    /// A silently shrinking irreversible list would read as reassurance.
    @Test("the irreversible list still names the write that deletes before it creates")
    func irreversibleListNamesScreenshotSync() async throws {
        let data = try await commandData()
        let irreversible = try #require(data["irreversible"] as? [[String: Any]])
        let keys = irreversible.compactMap { $0["key"] as? String }
        #expect(keys.contains("sync-app-store-screenshots"))
        #expect(keys.contains("upload"))
        #expect(keys.contains("request-app-store-release"))
    }
}
