import AppKit
import ArgumentParser
import Foundation
import PellarASC
import PellarCore
import PellarExecution

struct AdsSetupCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "setup",
        abstract: "Resume local Apple Ads onboarding through init --goal apple-ads. No network or clipboard access.")
    @OptionGroup var global: GlobalOptions
    @Option(name: .long, help: "Apple Ads profile to inspect or prepare.") var profile: String?
    @Option(name: .long, help: "Existing private Apple Ads directory to offer for import.") var adsDirectory: String?
    @Flag(name: .long, help: "Prepare a new local key for a new profile. Never replace an existing key.") var prepare = false

    func run() throws {
        try AdsOnboarding.start(command: "aso setup", profile: profile, directory: adsDirectory,
            answers: prepare ? ["ads_key=generate"] : [], noProbe: false, paste: false)
    }
}

enum AdsOnboarding {
    @TaskLocal static var clipboard: (@Sendable () -> String?)?

    private static func readPaste() throws -> AdsIdentifiers {
        let text: String?
        if let clipboard { text = clipboard() }
        else { text = NSPasteboard.general.string(forType: .string) }
        guard let text else {
            throw LocalConfiguration.invalid("No text available. Copy the Apple Ads identifier block locally and approve one clipboard read.")
        }
        return try AdsIdentifiers(block: text)
    }

    static let unverified = ["search_term_popularity", "campaign_writes"]
    private static let flags = ["--json", "--non-interactive"]

    static func start(command: String, profile: String?, directory: String?, answers: [String], noProbe: Bool,
                      paste: Bool) throws {
        do {
            try configure(command: command, profile: profile, directory: directory, answers: answers, noProbe: noProbe, paste: paste)
        } catch {
            let failure = CommandFailure.map(error, action: "configure Apple Ads", style: .plan)
            var retry = ["pellar", "init", "--goal", "apple-ads"]
            if let profile, ProfileName.isValid(profile) { retry += ["--profile", profile] }
            if let directory, failure.code == .configurationError { retry += ["--ads-directory", directory] }
            if noProbe { retry.append("--no-probe") }
            let progress = try SetupProgress(goal: .appleAds, stage: .credentials, status: .blocked,
                nextAction: .blocked(reason: failure.message, command: retry + flags),
                notValidated: ["apple_ads_access"] + unverified)
            throw OpsError(code: failure.code, message: failure.message, details: ["setup": progress.json])
        }
    }

    private static func configure(command: String, profile: String?, directory: String?, answers: [String],
                                  noProbe: Bool, paste: Bool) throws {
        let env = ASCOverrides.effectiveEnvironment
        guard let home = env["HOME"], home.hasPrefix("/"), home != "/" else {
            throw OpsError(code: .usageError, message: "Choose a private absolute home directory.")
        }
        try LocalConfiguration.requireAbsoluteNormalized(home, "HOME")
        if let directory {
            guard directory.hasPrefix("/"), directory != "/", !directory.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }),
                  directory.rangeOfCharacter(from: .controlCharacters) == nil else {
                throw OpsError(code: .usageError, message: "Choose an absolute legacy Ads directory without parent references.")
            }
        }
        let path = try LocalConfiguration.path()
        let previous = try LocalConfiguration.loadIfPresent()?.configuration
        var local = previous ?? .empty
        let name = try local.adsName(profile)
        let legacy = directory ?? home + "/.config/pellar/apple-ads"
        let key = home + "/" + KeySetup.keyHome + "/AppleAds_" + name + ".pem"
        let retry = ["pellar", "init", "--goal", "apple-ads", "--profile", name] + (noProbe ? ["--no-probe"] : [])
        let doctor = ["pellar", "doctor", "--goal", "apple-ads", "--profile", name] + (noProbe ? ["--no-probe"] : []) + flags
        let identity = ["profile": SetupProgress.Identity(value: name, provenance: .configured, source: path)]
        var written = false, generated = false
        func emit(_ progress: SetupProgress, _ lines: [String]) {
            ASCCommandSupport.emit(subcommand: command, data: [
                "configPath": .string(path), "profile": .string(name), "provider": "apple-ads",
                "configurationWritten": .bool(written), "projectConfigurationWritten": false,
                "secretsWritten": .bool(generated), "setup": progress.json
            ], human: ["Apple Ads  " + name] + lines)
        }
        var selected = local.adsProfiles[name]
        if selected == nil {
            guard !paste else { throw LocalConfiguration.invalid("Prepare the Apple Ads profile before importing identifiers.") }
            let referenced = local.adsProfiles.values.contains { $0.privateKeyPath == legacy + "/private-key.pem" }
            if directory != nil && referenced { throw LocalConfiguration.invalid("This directory already belongs to an Apple Ads profile.") }
            let existing = try !referenced && AdsProfile.hasLegacyKey(in: legacy, required: directory != nil)
            if !existing && local.adsProfiles.values.contains(where: { $0.privateKeyPath == key }) {
                throw LocalConfiguration.invalid("This key belongs to another Apple Ads profile. Choose a distinct new name.")
            }
            let canReuse = try !existing && AdsProfile.inspectKey(at: key)
            let action = existing ? "import" : (canReuse ? "reuse" : "generate")
            let destination = existing ? legacy : key
            let explanation = existing ? "Save the Apple Ads identifiers and reference the existing key without moving or rewriting its files?"
                : (canReuse ? "Reuse the existing P-256 file for this Apple Ads profile?"
                    : "Confirm an API Read Only user for research or a separate authorized Ads manager for campaign work. Create a new private P-256 key and save a pending Apple Ads profile?")
            if answers.isEmpty {
                let choice = InitQuestion(id: "ads_key", prompt: explanation + " " + destination
                    + " Use Pellar 0.67.0 or newer for all clients sharing this config.", options: [action])
                let continuation = retry + (existing ? ["--ads-directory", legacy] : []) + flags
                try emit(SetupProgress(goal: .appleAds, stage: .credentials, status: .needsAnswer,
                    nextAction: .answer(questions: [choice], command: continuation),
                    notValidated: ["apple_ads_access"] + unverified), [choice.prompt, "Continue with --answer ads_key=" + action])
                return
            }
            guard answers == ["ads_key=" + action] else {
                throw OpsError(code: .usageError, message: "Check the current Apple Ads setup and confirm only the offered key action.")
            }
            selected = try existing ? AdsProfile.legacy(directory: legacy) : AdsProfile.prepare(path: key, generate: !canReuse)
            generated = !existing && !canReuse
        } else if directory != nil || (!answers.isEmpty && answers != ["ads_key=generate"] && answers != ["ads_identifiers=replace"]) {
            throw OpsError(code: .usageError, message: "This profile exists. Resume it by name without a legacy directory or key action.")
        }
        guard var selected else { throw LocalConfiguration.invalid("Missing Apple Ads profile.") }
        if paste {
            guard profile != nil, answers == (selected.identifiers == nil ? [] : ["ads_identifiers=replace"]) else {
                throw OpsError(code: .usageError, message: "Select the exact profile and explicitly confirm replacement of existing identifiers.")
            }
            _ = try selected.publicKey()
            selected.identifiers = try readPaste()
        } else if answers == ["ads_identifiers=replace"] {
            throw OpsError(code: .usageError, message: "Identifier replacement needs an explicitly approved clipboard import.")
        }
        if !noProbe && !paste && selected.identifiers != nil { _ = try selected.publicKey() }
        local.adsProfiles[name] = selected
        if local != previous {
            written = try local.commit(replacing: previous, at: path)
        }
        if selected.identifiers == nil {
            let publicKey = try selected.publicKey()
            let message = "Register this public key in Apple Ads Account Settings → API if needed. Copy the complete labeled clientId, teamId and keyId block. Confirm one local clipboard read before continuing."
            let action: JSONValue = ["kind": "register_apple_ads_public_key", "instruction": .string(message),
                                     "publicKeyPEM": .string(publicKey), "readsClipboardOnce": true]
            try emit(SetupProgress(goal: .appleAds, stage: .credentials, status: .needsAction,
                nextAction: .act(actions: [action], command: retry + ["--import-ads-clipboard"] + flags),
                identity: identity, notValidated: ["apple_ads_access"] + unverified),
                [publicKey, message, "After copying, run " + InitSetupFlow.argv(retry + ["--import-ads-clipboard"])])
        } else {
            try emit(SetupProgress(goal: .appleAds, stage: .verification, status: .ready,
                nextAction: .run(command: doctor), identity: identity, notValidated: ["apple_ads_access"] + unverified),
                ["Local registration configured. Check access with " + InitSetupFlow.argv(doctor)])
        }
    }
}

extension AdsOnboarding {
    static func doctor(profile: String?, noProbe: Bool) async throws {
        let local = try LocalConfiguration.loadIfPresent()?.configuration ?? .empty
        let name = try local.adsName(profile)
        let selection = ["--goal", "apple-ads", "--profile", name] + (noProbe ? ["--no-probe"] : []) + flags
        var report = SetupDoctorReport(goal: .appleAds, retryCommand: ["pellar", "doctor"] + selection)
        do {
            guard let profile = local.adsProfiles[name], profile.identifiers != nil else {
                throw LocalConfiguration.invalid("Finish Apple Ads onboarding with init --goal apple-ads.")
            }
            report.identify("profile", name, source: try LocalConfiguration.path())
            report.add("apple_ads_profile", .pass, "Local Apple Ads metadata configured.")
            if noProbe {
                report.add("apple_ads_access", .unknown, "Offline check only. Run doctor without --no-probe to verify Apple Ads access.")
            } else {
                let rows = try await AdsInsights.connect(profile: profile, http: StoreResearchOverrides.http).accounts()
                guard !rows.isEmpty else {
                    throw OpsError(code: .authorizationError, message: "No accessible Apple Ads accounts. Check invitation acceptance and group scope.")
                }
                report.add("apple_ads_access", .pass, "OAuth and account discovery verified. Select an account before research or campaign work. Write access remains unverified.",
                           evidence: ["accountCount": .int(rows.count)])
            }
        } catch {
            report.record("apple_ads_access", error: error,
                repair: (error as? OpsError)?.code == .configurationError ? ["pellar", "init"] + selection : nil)
        }
        try report.emit()
    }
}
