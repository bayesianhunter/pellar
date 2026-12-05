import Foundation
import PellarCore
import PellarExecution

enum CrashSymbolsSetup {
    struct Pending: Codable, Equatable, Sendable {
        var organization: String?
        var project: String?
        var regionURL: String?
        var sdkIntegrated: Bool?
        var symbolUploadIntegrated: Bool?
        enum CodingKeys: String, CodingKey { case organization, project, regionURL, sdkIntegrated, symbolUploadIntegrated }
        init() {}
        init(from decoder: Decoder) throws {
            let raw = try decoder.singleValueContainer().decode([String: JSONValue].self)
            let allowed = Set(["organization", "project", "regionURL", "sdkIntegrated", "symbolUploadIntegrated"])
            guard Set(raw.keys).isSubset(of: allowed) else {
                throw OpsError(code: .configurationError, message: "Pending crash-symbol setup has unknown fields; credentials never belong in registry JSON.")
            }
            let values = try decoder.container(keyedBy: CodingKeys.self)
            organization = try values.decodeIfPresent(String.self, forKey: .organization)
            project = try values.decodeIfPresent(String.self, forKey: .project)
            regionURL = try values.decodeIfPresent(String.self, forKey: .regionURL)
            sdkIntegrated = try values.decodeIfPresent(Bool.self, forKey: .sdkIntegrated)
            symbolUploadIntegrated = try values.decodeIfPresent(Bool.self, forKey: .symbolUploadIntegrated)
        }

        var requirement: ReleasePlan.CrashSymbolsRequirement? {
            guard let organization, let project, let regionURL else { return nil }
            return .init(provider: .sentry, organization: organization, project: project, regionURL: regionURL)
        }
        var issues: [String] {
            ReleasePlan.CrashSymbolsRequirement(
                provider: .sentry, organization: organization ?? "pending", project: project ?? "pending",
                regionURL: regionURL ?? "https://sentry.io").issues
        }
        var json: JSONValue {
            .object([
                "organization": organization.map(JSONValue.string) ?? .null,
                "project": project.map(JSONValue.string) ?? .null,
                "regionURL": regionURL.map(JSONValue.string) ?? .null,
                "sdkIntegrated": sdkIntegrated.map(JSONValue.bool) ?? .null,
                "symbolUploadIntegrated": symbolUploadIntegrated.map(JSONValue.bool) ?? .null,
            ])
        }
    }

    struct Result {
        var object: [String: JSONValue]
        var questions: [InitQuestion] = []
        var actions: [JSONValue] = []
        var checks: [String: JSONValue] = [:]
        var complete = false
        var status = "unconfigured"
        var json: JSONValue {
            .object(["complete": .bool(complete), "status": .string(status),
                     "questions": .array(questions.map(\.json)), "actions": .array(actions),
                     "checks": .object(checks), "remoteWrites": .bool(false), "secretsWritten": .bool(false)])
        }
    }

    @TaskLocal static var probe: (@Sendable (ReleasePlan.CrashSymbolsRequirement) async throws -> Void)?

    static func credentialAction(_ requirement: ReleasePlan.CrashSymbolsRequirement) -> JSONValue {
        .object(["kind": .string("create_keychain_item"), "service": .string(requirement.keychainService), "account": .string("pellar"), "requiredScope": .string("org:ci"), "instruction": .string("Create or select the existing project's Sentry organization token, then enter it directly in Keychain Access. Never send it to chat, files, or --answer. Rerun setup afterward.")])
    }

    static func preview(_ object: [String: JSONValue]) -> Result {
        var result = Result(object: object)
        if object["crashSymbolsSetup"] != nil && object["crashSymbolsSetup"] != .null {
            result.status = "configuring_sentry"
        } else if let choice = object["crashSymbols"] {
            result.complete = true
            result.status = choice == .null ? "disabled" : "configured_sentry"
            if choice != .null {
                result.checks["providerReadAccess"] = .string("not_probed_existing_configuration")
                if let requirement = try? JSONDecoder().decode(ReleasePlan.CrashSymbolsRequirement.self, from: CanonicalJSON.data(for: choice)) {
                    result.checks["destination"] = try? CanonicalJSON.value(from: CanonicalJSON.data(for: requirement))
                    if !KeychainPresence.exists(service: requirement.keychainService, account: "pellar") {
                        result.complete = false; result.status = "configured_sentry_needs_credential"
                        result.checks["credential"] = .string("missing")
                        result.actions.append(credentialAction(requirement))
                    }
                }
            }
        } else {
            result.questions = [.init(id: "crash_symbols", prompt: "Use Sentry for this project's crash reporting and release symbols? Choosing none keeps the base archive/dSYM release flow.", options: ["sentry", "none"])]
        }
        return result
    }

    static func advance(_ object: [String: JSONValue], answers: [String: String], noProbe: Bool) async throws -> Result {
        let allowed: Set<String> = ["crash_symbols", "sentry_organization", "sentry_project", "sentry_region", "sentry_sdk", "sentry_symbol_upload"]
        guard Set(answers.keys).isSubset(of: allowed) else {
            throw OpsError(code: .usageError, message: "Unknown setup answer; never pass a token, password or DSN as an answer.")
        }
        var result = preview(object)
        if object["crashSymbols"] != nil && (object["crashSymbolsSetup"] == nil || object["crashSymbolsSetup"] == .null) {
            var expected = ["crash_symbols": "none"]
            if object["crashSymbols"] != .null {
                let existing = try JSONDecoder().decode(ReleasePlan.CrashSymbolsRequirement.self,
                    from: CanonicalJSON.data(for: object["crashSymbols"]!))
                expected = ["crash_symbols": "sentry", "sentry_organization": existing.organization,
                            "sentry_project": existing.project, "sentry_region": existing.regionURL,
                            "sentry_sdk": "done", "sentry_symbol_upload": "done"]
            }
            guard answers.allSatisfy({ expected[$0.key] == $0.value }) else {
                throw OpsError(code: .usageError, message: "The saved crash-symbol choice is retained. Reconfiguring an active provider is not supported by this setup workflow.")
            }
            return result
        }
        var pending = try object["crashSymbolsSetup"].flatMap { $0 == .null ? nil : $0 }.map {
            try JSONDecoder().decode(Pending.self, from: CanonicalJSON.data(for: $0))
        }
        if pending == nil {
            guard let choice = answers["crash_symbols"] else {
                guard answers.isEmpty else {
                    throw OpsError(code: .usageError, message: "Answer crash_symbols (sentry or none) first; Sentry answers apply only after choosing sentry.")
                }
                return result
            }
            guard choice == "none" || choice == "sentry" else {
                throw OpsError(code: .usageError, message: "crash_symbols must be sentry or none.")
            }
            if choice == "none" {
                guard answers.count == 1 else {
                    throw OpsError(code: .usageError, message: "Sentry answers cannot accompany a none choice.")
                }
                result.object["crashSymbols"] = .null
                result.complete = true; result.status = "disabled"; result.questions = []
                return result
            }
            pending = Pending()
        } else if let choice = answers["crash_symbols"], choice != "sentry" {
            // A pending choice may be declined before it becomes an active provider binding.
            guard choice == "none", answers.count == 1 else {
                throw OpsError(code: .usageError, message: "While Sentry setup is pending, crash_symbols accepts only sentry, or none alone to stop it.")
            }
            result.object.removeValue(forKey: "crashSymbolsSetup")
            result.object["crashSymbols"] = .null
            result.complete = true; result.status = "disabled"; result.questions = []; result.actions = []
            return result
        }
        var state = pending!
        if let value = answers["sentry_organization"] { state.organization = value }
        if let value = answers["sentry_project"] { state.project = value }
        if let value = answers["sentry_region"] { state.regionURL = value }
        for (id, keyPath) in [("sentry_sdk", \Pending.sdkIntegrated), ("sentry_symbol_upload", \Pending.symbolUploadIntegrated)] {
            if let value = answers[id] {
                guard value == "done" || value == "pending" else {
                    throw OpsError(code: .usageError, message: "Integration answers must be done or pending.")
                }
                state[keyPath: keyPath] = value == "done"
            }
        }
        guard state.issues.isEmpty else {
            throw OpsError(code: .usageError, message: state.issues.joined(separator: "; "))
        }
        result.questions = []
        if state.organization == nil || state.project == nil {
            result.actions.append(.object(["kind": .string("select_sentry_project"), "url": .string("https://sentry.io/"), "instruction": .string("Guide the owner through selecting or creating the Sentry organization/project, then record its exact slugs and region. This command never creates remote resources; any automated remote creation needs its own exact confirmation.")]))
        }
        if state.organization == nil { result.questions.append(.init(id: "sentry_organization", prompt: "Existing Sentry organization slug", options: nil)) }
        if state.project == nil { result.questions.append(.init(id: "sentry_project", prompt: "Existing Sentry project slug", options: nil)) }
        if state.regionURL == nil { result.questions.append(.init(id: "sentry_region", prompt: "Sentry region origin (for example https://us.sentry.io)", options: nil)) }
        if state.sdkIntegrated != true {
            result.questions.append(.init(id: "sentry_sdk", prompt: "After implementing and locally validating the app SDK/DSN integration, mark done; otherwise keep pending.", options: ["done", "pending"]))
            result.actions.append(.object(["kind": .string("integrate_sdk"), "instruction": .string("Follow the app's AGENTS.md and current Sentry Apple SDK documentation. Implement SDK initialization and the intended data collection settings in the app; validate locally before answering done. Do not transmit test events or change telemetry policy implicitly.")]))
        }
        if state.symbolUploadIntegrated != true {
            result.questions.append(.init(id: "sentry_symbol_upload", prompt: "After implementing and locally validating archive-only symbol-upload wiring using the plan-bound destination, mark done; otherwise keep pending. A real provider upload is verified during release.", options: ["done", "pending"]))
            result.actions.append(.object(["kind": .string("integrate_symbol_upload"), "instruction": .string("Configure archive-only dSYM upload with sentry-cli, honoring SENTRY_ORG/SENTRY_PROJECT/SENTRY_URL and keeping the token in Keychain. Preserve matching archive symbols and fail release archives on upload errors.")]))
        }
        result.object.removeValue(forKey: "crashSymbols")
        result.object["crashSymbolsSetup"] = state.json
        result.status = "configuring_sentry"
        result.checks["sdkIntegration"] = .string(state.sdkIntegrated == true ? "declared_complete" : "pending")
        result.checks["symbolUploadIntegration"] = .string(state.symbolUploadIntegrated == true ? "declared_complete" : "pending")
        result.checks["symbolUploadAccess"] = .string("not_exercised")
        guard let requirement = state.requirement else { return result }
        result.checks["destination"] = try CanonicalJSON.value(from: CanonicalJSON.data(for: requirement))
        guard result.questions.isEmpty else { return result }
        guard KeychainPresence.exists(service: requirement.keychainService, account: "pellar") else {
            result.checks["credential"] = .string("missing")
            result.actions.append(credentialAction(requirement))
            return result
        }
        result.checks["credential"] = .string("present")
        guard !noProbe else {
            result.checks["providerReadAccess"] = .string("unverified")
            result.actions.append(.object(["kind": .string("verify_provider"), "instruction": .string("Rerun projects configure with --online to verify the exact Sentry destination read-only.")]))
            return result
        }
        do {
            if let probe { try await probe(requirement) } else { try await SentrySetupProbe.verify(requirement) }
            result.checks["providerReadAccess"] = .string("verified")
        } catch {
            if error is CancellationError || (error as? URLError)?.code == .cancelled { throw CancellationError() }
            result.checks["providerReadAccess"] = .string("blocked")
            if let failure = error as? OpsError {
                result.checks["providerReadErrorCode"] = .string(failure.code.rawValue)
                if let status = failure.details?["httpStatus"] { result.checks["providerHTTPStatus"] = status }
            } else if let failure = error as? URLError {
                result.checks["providerReadErrorCode"] = .string("transport_error_\(failure.code.rawValue)")
            }
            result.actions.append(.object(["kind": .string("repair_provider_access"), "instruction": .string("Check the exact organization, project, region and Keychain token permissions, then rerun. No remote configuration was changed.")]))
            return result
        }
        guard result.questions.isEmpty else { return result }
        result.object.removeValue(forKey: "crashSymbolsSetup")
        result.object["crashSymbols"] = try CanonicalJSON.value(from: CanonicalJSON.data(for: requirement))
        result.complete = true; result.status = "configured_sentry"
        return result
    }
}
