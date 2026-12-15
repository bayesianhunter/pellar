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

    @Test("setup guide explains Xcode package resolution with no-probe")
    func noProbeSetupExplainsXcodePackageResolution() async throws {
        let data = try await commandData(["guide", "--topic", "setup"])
        let steps = try #require(data["steps"] as? [String])
        #expect(steps.contains { $0.contains("--no-probe") && $0.contains("ASC and Sentry") && $0.contains("resolve Swift packages") })
    }

    @Test("cold-start guide lookups resolve to the executable API route", .enabled(if: ProcessInfo.processInfo.environment["PELLAR_OPENAPI_SPEC_PATH"] != nil, "Requires the pinned external Apple schema"),
          arguments: [
            ("reports", "/v1/analyticsReportRequests", "exact_plan"),
            ("api", "/v1/customerReviewResponses", "exact_plan"),
            ("api", "/v1/subscriptionSubmissions", "native_workflow_required"),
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
        if expectedRoute == "native_workflow_required" {
            #expect(coverage["integration"] as? String == "not_integrated")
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
