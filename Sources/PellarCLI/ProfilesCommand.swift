import ArgumentParser
import Foundation
import PellarASC
import PellarCore

public struct ProfilesCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "profiles",
        abstract: "List and manage machine-local credential profile labels.",
        subcommands: [ProfilesListCommand.self, ProfilesRenameCommand.self, ProfilesUpdateCommand.self, ProfilesDeleteCommand.self])
    @OptionGroup public var global: GlobalOptions
    public init() {}
}

private enum ProfileReferences {
    static func paths(to name: String, in local: LocalConfiguration) -> [String] {
        var paths: [String] = []
        if local.defaultProfile == name { paths.append("/defaultProfile") }
        paths += local.capabilityProfiles.filter { $0.value == name }.keys.map { "/capabilityProfiles/\($0.rawValue)" }
        paths += local.projects.filter { $0.value.profile == name }.keys.map { "/projects/\($0)/profile" }
        for (id, project) in local.projects {
            paths += project.capabilityProfiles.filter { $0.value == name }.keys.map { "/projects/\(id)/capabilityProfiles/\($0.rawValue)" }
        }
        return paths.sorted()
    }
    static func load() throws -> (LocalConfiguration, String) {
        guard let loaded = try LocalConfiguration.loadIfPresent() else {
            throw OpsError(code: .configurationError, message: "No local configuration; run pellar init.")
        }
        return (loaded.configuration, loaded.path)
    }
    static func routes(_ local: LocalConfiguration) -> JSONValue {
        .object(Dictionary(uniqueKeysWithValues: local.capabilityProfiles.map { ($0.key.rawValue, .string($0.value)) }))
    }
}

public struct ProfilesListCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "list", abstract: "List profile labels and their local references; no key or Keychain value is read.")
    @OptionGroup public var global: GlobalOptions
    public init() {}
    public func run() throws {
        let path = try LocalConfiguration.path()
        let local = try LocalConfiguration.loadIfPresent()?.configuration ?? .empty
        var human = ["NAME  KEY_ID  DEFAULT  ROUTES  PROJECTS  METADATA"]
        let entries: [JSONValue] = (Array(local.profiles.keys) + local.adsProfiles.keys).sorted().map { name in
            if let ads = local.adsProfiles[name] {
                let state = ads.identifiers == nil ? "needs_registration" : "configured"
                human.append("\(name)  Apple Ads  \(state)  access unverified")
                human.append("  key: \(ads.privateKeyPath)")
                return ["name": .string(name), "provider": "apple-ads", "kind": "apple-ads",
                    "default": false, "privateKeyPath": .string(ads.privateKeyPath), "metadataStatus": .string(state),
                    "references": [], "routes": [], "projects": [], "projectRoutes": [], "keyID": .null]
            }
            // This only reads identity metadata, never a private-key file.
            let identity = try? local.credentialProfile(explicit: name, project: nil)
            let routes = local.capabilityProfiles.filter { $0.value == name }.keys.sorted().map(\.rawValue)
            let projects = local.projects.filter { $0.value.profile == name }.keys.sorted()
            let projectRoutes = local.projects.sorted(by: { $0.key < $1.key }).flatMap { id, project in
                project.capabilityProfiles.filter { $0.value == name }.keys.sorted().map { id + ":" + $0.rawValue }
            }
            let kind: String
            switch local.profiles[name]! { case .ascConfig: kind = "ascConfigPath"; case .inline: kind = "inline" }
            let metadata = identity == nil ? "unavailable" : "available"
            human.append("\(name)  \(identity?.identity.keyID ?? "-")  \(local.defaultProfile == name)  \((routes + projectRoutes).joined(separator: ","))  \(projects.joined(separator: ","))  \(metadata)")
            human.append("  key: \(identity?.privateKeyPath ?? "unavailable"); role and API permissions unverified (configured routes describe selection only)")
            var fields = CredentialPresentation.metadata(identity)
            fields.merge(["provider": "app-store-connect", "name": .string(name), "keyID": identity.map { .string($0.identity.keyID) } ?? .null,
                "kind": .string(kind), "default": .bool(local.defaultProfile == name),
                "references": .array(ProfileReferences.paths(to: name, in: local).map(JSONValue.string)),
                "routes": .array(routes.map(JSONValue.string)), "projects": .array(projects.map(JSONValue.string)),
                "projectRoutes": .array(projectRoutes.map(JSONValue.string)),
                "issuerStatus": local.profiles[name]!.issuerStatus.map { .string($0.rawValue) } ?? .null,
                "metadataStatus": .string(metadata)]) { _, new in new }
            return .object(fields)
        }
        ASCCommandSupport.emit(subcommand: "profiles list", data: ["configPath": .string(path),
            "defaultProfile": local.defaultProfile.map(JSONValue.string) ?? .null,
            "capabilityProfiles": ProfileReferences.routes(local), "profiles": .array(entries),
            "credentialStorage": CredentialPresentation.storage], human: human)
    }
}

public struct ProfilesRenameCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "rename", abstract: "Rename a profile and every reference in the same configuration; no alias is retained.")
    @OptionGroup public var global: GlobalOptions
    @Argument(help: "The configured profile name, matched exactly.") var oldName: String
    @Option(name: .customLong("new-name"), help: "New case-sensitive label.") var newName: String
    public init() {}
    public func run() throws {
        try ProfileName.require(newName)
        var (local, path) = try ProfileReferences.load()
        let expected = local
        guard local.hasProfile(oldName) else {
            throw OpsError(code: .configurationError, message: "Unknown profile \(oldName).")
        }
        let changed = oldName != newName
        let references = changed ? ProfileReferences.paths(to: oldName, in: local) : []
        if changed {
            guard !local.hasProfile(newName) else {
                throw OpsError(code: .configurationError, message: "Profile \(newName) already exists; it will not be overwritten.")
            }
            if let ads = local.adsProfiles.removeValue(forKey: oldName) {
                local.adsProfiles[newName] = ads
            } else {
                local.profiles[newName] = local.profiles.removeValue(forKey: oldName)
            }
            if local.defaultProfile == oldName { local.defaultProfile = newName }
            for capability in Array(local.capabilityProfiles.keys) where local.capabilityProfiles[capability] == oldName {
                local.capabilityProfiles[capability] = newName
            }
            for id in Array(local.projects.keys) {
                var project = local.projects[id]!
                if project.profile == oldName { project.profile = newName }
                project.capabilityProfiles = project.capabilityProfiles.mapValues { $0 == oldName ? newName : $0 }
                local.projects[id] = project
            }
        }
        _ = try local.commit(replacing: expected, at: path)
        ASCCommandSupport.emit(subcommand: "profiles rename", data: ["configPath": .string(path),
            "oldName": .string(oldName), "newName": .string(newName), "changed": .bool(changed),
            "updatedReferences": .array(references.map(JSONValue.string)),
            "defaultProfile": local.defaultProfile.map(JSONValue.string) ?? .null,
            "capabilityProfiles": ProfileReferences.routes(local), "secretsWritten": .bool(false)],
            human: [changed ? "renamed \(oldName) to \(newName)" : "profile \(oldName) unchanged"])
    }
}

public struct ProfilesUpdateCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "update",
        abstract: "Correct a team issuer ID or explicitly replace Apple Ads identifiers. Verify separately with doctor.")
    @OptionGroup public var global: GlobalOptions
    @Argument(help: "The configured team profile, matched exactly.") var name: String
    @Option(name: .customLong("issuer-id"), help: "Issuer ID (UUID) of the team that owns the profile's key.") var issuerID: String?
    @Flag(name: .customLong("import-ads-clipboard"), help: "Replace Apple Ads identifiers from the clipboard once after owner approval.")
    var importAdsClipboard = false
    public init() {}
    public func run() throws {
        if importAdsClipboard {
            guard issuerID == nil else { throw OpsError(code: .usageError, message: "Choose exactly one provider to update.") }
            try AdsOnboarding.start(command: "profiles update", profile: name, directory: nil,
                answers: ["ads_identifiers=replace"], noProbe: false, paste: true)
            return
        }
        guard let issuerID else { throw OpsError(code: .usageError, message: "Choose --issuer-id or --import-ads-clipboard.") }
        var (local, path) = try ProfileReferences.load()
        let expected = local
        let previous = try local.replaceIssuer(issuerID, profile: name)
        let changed = try local.commit(replacing: expected, at: path)
        ASCCommandSupport.emit(subcommand: "profiles update", data: ["configPath": .string(path), "name": .string(name),
            "keyID": .string(previous.keyID), "previousIssuerID": .string(previous.issuerID), "issuerID": .string(issuerID),
            "issuerStatus": local.profiles[name]?.issuerStatus.map { .string($0.rawValue) } ?? .null,
            "changed": .bool(changed), "secretsWritten": .bool(false)],
            human: [changed ? "profile \(name) now uses issuer ID \(issuerID) (unverified until the next online read)"
                : "profile \(name) already uses issuer ID \(issuerID)"])
    }
}

public struct ProfilesDeleteCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "delete", abstract: "Remove an unreferenced local label; key files and Apple keys remain unchanged.")
    @OptionGroup public var global: GlobalOptions
    @Argument(help: "The unreferenced profile to remove.") var name: String
    public init() {}
    public func run() throws {
        var (local, path) = try ProfileReferences.load()
        let expected = local
        guard local.hasProfile(name) else {
            throw OpsError(code: .configurationError, message: "Unknown profile \(name).")
        }
        let references = ProfileReferences.paths(to: name, in: local)
        guard references.isEmpty else {
            throw OpsError(code: .configurationError, message: "Profile \(name) is referenced; choose another profile before deleting it.",
                details: ["references": .array(references.map(JSONValue.string))])
        }
        local.profiles.removeValue(forKey: name)
        local.adsProfiles.removeValue(forKey: name)
        _ = try local.commit(replacing: expected, at: path)
        ASCCommandSupport.emit(subcommand: "profiles delete", data: ["configPath": .string(path),
            "name": .string(name), "changed": .bool(true), "removedReferences": .array([]), "secretsWritten": .bool(false)],
            human: ["removed local label \(name); key files were not deleted and init may discover the key again"])
    }
}
