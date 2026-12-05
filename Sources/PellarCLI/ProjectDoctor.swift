import PellarASC
import PellarCore
import PellarExecution
import Foundation
import Security

/// Existence-only Keychain lookup: the query asks for no data and no
/// attributes, and never shows UI, so no secret value is ever read.
enum KeychainPresence {
    /// Test seam; production uses the real Keychain.
    @TaskLocal static var override: (@Sendable (_ service: String, _ account: String) -> Bool)?

    static func exists(service: String, account: String) -> Bool {
        if let override { return override(service, account) }
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
            kSecMatchLimit: kSecMatchLimitOne,
            kSecReturnData: false,
            kSecReturnAttributes: false,
            kSecUseAuthenticationUI: kSecUseAuthenticationUISkip,
        ]
        let status = SecItemCopyMatching(query as CFDictionary, nil)
        // An item that exists but would need UI to read still exists.
        return status == errSecSuccess || status == errSecInteractionNotAllowed
    }
}

struct ProjectDoctor {
    /// The locators Pellar itself queries; local configuration cannot override them.
    static func derivedLocators(_ target: ReleaseProjectDescriptor) -> [LocalConfiguration.KeychainLocator] {
        var locators = [LocalConfiguration.KeychainLocator(
            purpose: .reviewDemoAccount,
            service: ReleasePlan.TestFlightIntent.ReviewAccess.keychainLocator(for: target.expectedBundleIdentifier).identifier,
            account: "pellar")]
        if let crash = target.crashSymbols {
            locators.append(.init(purpose: .crashSymbols, service: crash.keychainService, account: "pellar"))
        }
        return locators
    }

    static func inspect(_ target: ReleaseProjectDescriptor, goal: SetupProgress.Goal,
                        local: LocalConfiguration?, noProbe: Bool, configureContext: [String], runner: any CommandRunning,
                        report: inout SetupDoctorReport) async {
        report.identify("projectID", target.id, source: "project registry")
        report.identify("bundleID", target.expectedBundleIdentifier, source: "project registry")
        if let app = target.ascAppID { report.identify("appID", app, source: "project registry") }
        guard goal != .reports else { return }
        report.identify("scheme", target.xcode.scheme, source: "project registry")
        report.identify("container", target.xcode.path, source: "project registry")
        report.identify("configuration", target.xcode.configuration, source: "project registry")
        report.identify("signingTeamID", target.expectedTeamID, source: "project registry; signing not verified")
        do {
            let checkout = try ReleaseProjectRegistry.checkoutPath(nil, project: target)
            _ = try target.container(in: checkout)
            report.identify("checkout", checkout, source: "project checkout configuration")
            report.add("project_identity", .pass, "Configured checkout, container and project identity are valid; Xcode settings were not probed.")
            if goal.isRelease {
                if noProbe {
                    report.add("checkout", .unknown, "Clean source identity was not probed under --no-probe.")
                } else {
                    do {
                        let commit = try await ReleaseProjectRegistry.verifyCheckout(project: target, checkout: checkout, runner: runner)
                        report.add("checkout", .pass, "Clean checkout and origin match the registered project.", evidence: ["commit": .string(commit)])
                    } catch { report.record("checkout", error: error) }
                }
            }
        } catch { report.record("project_identity", error: error) }
        guard goal.isRelease else { return }
        if target.releaseEnabled {
            report.add("release_policy", .pass, "Registry permits separately authorized release execution.")
        } else {
            report.record("release_policy", error: OpsError(code: .configurationError, message: "The project has a release hold."),
                          repair: target.configureCommand("release", goal: goal, context: configureContext))
        }
        do {
            try target.requireCrashSymbolsReady(goal: goal, context: configureContext)
            report.add("crash_symbols_setup", .pass, "The required crash-symbol provider choice is configured.")
        } catch { report.record("crash_symbols_setup", error: error, repair: target.configureCommand("crash-symbols", goal: goal, context: configureContext)) }
        do {
            try target.requireCompletionReady(goal: goal, context: configureContext)
            report.add("completion_policy", .pass, "The release completion choice is configured.")
        } catch { report.record("completion_policy", error: error, repair: target.configureCommand("completion", goal: goal, context: configureContext)) }
        inspectKeychainLocators(target, local: local, noProbe: noProbe, report: &report)
    }

    private static func inspectKeychainLocators(_ target: ReleaseProjectDescriptor, local: LocalConfiguration?,
                                                noProbe: Bool, report: inout SetupDoctorReport) {
        let derived = derivedLocators(target)
        let configured = local?.projects[target.id]?.keychainLocators ?? []
        for purpose in [LocalConfiguration.KeychainLocator.Purpose.reviewDemoAccount, .crashSymbols] {
            let entries = configured.filter { $0.purpose == purpose }
            let locator = derived.first { $0.purpose == purpose }
            if entries.contains(where: { $0 != locator }) {
                report.record("keychain_\(purpose.rawValue)", error: OpsError(code: .configurationError,
                    message: "Configured Keychain locator differs from the locator Pellar uses."))
                continue
            }
            guard let locator, purpose == .crashSymbols || !entries.isEmpty else { continue }
            let id = "keychain_\(purpose.rawValue)"
            if noProbe {
                report.add(id, .unknown, "Keychain presence was not queried under --no-probe.")
            } else if KeychainPresence.exists(service: locator.service, account: locator.account) {
                report.add(id, .pass, "Keychain item exists; its value and remote permissions were not verified.",
                           evidence: ["service": .string(locator.service), "account": .string(locator.account)])
            } else {
                report.record(id, error: OpsError(code: .configurationError,
                    message: "Required Keychain item is missing: \(locator.service) / \(locator.account)."))
            }
        }
    }
}
