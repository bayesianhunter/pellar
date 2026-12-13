import Darwin
import Foundation

public enum OfflineVerifier {
    /// Locations under a home directory that hold credentials or cached private data; offline runs must not read them.
    public static func credentialPaths(home: String) -> [String] {
        [".config/pellar", ".appstoreconnect", "Library/Keychains", "Library/Caches/Pellar"].map { home + "/" + $0 }
    }

    static func setupProgress(_ data: [String: Any], stage: String, status: String, action: String) throws -> [String: Any] {
        try DevelopmentIO.require(["complete", "keySetupComplete", "projectSetup", "questions", "nextCommand"].allSatisfy { data[$0] == nil }, "Setup must use a single progress projection")
        guard let setup = data["setup"] as? [String: Any], setup["goal"] as? String == "configure",
              setup["stage"] as? String == stage, setup["status"] as? String == status,
              let next = setup["nextAction"] as? [String: Any], next["kind"] as? String == action,
              let command = next["command"] as? [String], command.first == "pellar",
              command.contains("--no-probe"),
              let notValidated = setup["notValidated"] as? [String],
              notValidated.contains("upload"), notValidated.contains("mutation_permissions") else {
            throw DevelopmentError("Unexpected setup progress or unsafe continuation")
        }
        if action == "answer" {
            try DevelopmentIO.require((next["questions"] as? [[String: Any]])?.isEmpty == false, "Setup answer action requires questions")
        }
        return setup
    }

    public static func networkControl() throws {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        if descriptor < 0 {
            try DevelopmentIO.require(errno == EPERM, "Socket failed without sandbox denial")
        } else {
            defer { close(descriptor) }
            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); address.sin_family = sa_family_t(AF_INET)
            address.sin_port = UInt16(1).bigEndian; address.sin_addr.s_addr = inet_addr("127.0.0.1")
            let result = withUnsafePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            }
            try DevelopmentIO.require(result < 0 && errno == EPERM, "Network sandbox denial is not enforced")
        }
        print("network denial enforced")
    }

    public static func run(binary: URL, evidence: URL, deniedPaths: [String], verifierExecutable: URL) throws {
        try DevelopmentIO.require(evidence.path.hasPrefix("/") && !FileManager.default.fileExists(atPath: evidence.path), "Evidence directory must be new and absolute")
        try FileManager.default.createDirectory(at: evidence, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let home = evidence.appendingPathComponent("home"), standalone = evidence.appendingPathComponent("standalone")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: standalone, withIntermediateDirectories: false)
        let relocated = standalone.appendingPathComponent("pellar")
        try DistributionBuilder.copy(binary, relocated)
        let environment = ["PATH": "/nonexistent", "HOME": home.path, "CFFIXED_USER_HOME": home.path, "TMPDIR": evidence.path, "LANG": "en_US.UTF-8"]
        let control = evidence.appendingPathComponent("denied-control")
        try DevelopmentIO.write(Data("synthetic control".utf8), control)
        func quoted(_ text: String) throws -> String { String(decoding: try JSONSerialization.data(withJSONObject: text, options: .fragmentsAllowed), as: UTF8.self) }
        var profile = "(version 1)\n(allow default)\n(deny network*)\n"
        for path in deniedPaths { profile += "(deny file-read* (subpath \(try quoted(path))))\n" }
        profile += "(deny file-read* (literal \(try quoted(DevelopmentIO.canonicalPath(control)))))\n"
        let sandbox = evidence.appendingPathComponent("offline.sb")
        try DevelopmentIO.write(Data(profile.utf8), sandbox)
        let read = try DevelopmentIO.command("/usr/bin/sandbox-exec", ["-f", sandbox.path, "/bin/cat", control.path], environment: environment, check: false)
        let network = try DevelopmentIO.command("/usr/bin/sandbox-exec", ["-f", sandbox.path, verifierExecutable.path, "network-control"], environment: environment, check: false)
        try DevelopmentIO.write(DevelopmentIO.json(["readExitCode": read.status, "readError": String(decoding: read.error, as: UTF8.self), "networkExitCode": network.status, "networkOutput": String(decoding: network.output, as: UTF8.self), "networkError": String(decoding: network.error, as: UTF8.self)]), evidence.appendingPathComponent("denial-controls.json"))
        try DevelopmentIO.require(read.status != 0 && String(decoding: read.error, as: UTF8.self).contains("Operation not permitted") && network.status == 0 && String(decoding: network.output, as: UTF8.self).contains("network denial enforced"), "Sandbox denial positive controls failed")
        profile += "(deny file-read* (subpath \(try quoted(DevelopmentIO.canonicalPath(binary.deletingLastPathComponent())))))\n"
        profile += "(deny process-exec (literal \"/usr/bin/python3\") (literal \"/opt/homebrew/bin/python3\") (literal \"/usr/bin/swift\"))\n"
        let runtimeSandbox = evidence.appendingPathComponent("runtime.sb")
        try DevelopmentIO.write(Data(profile.utf8), runtimeSandbox)
        var results: [[String: Any]] = []
        func run(_ name: String, _ arguments: [String], expected: Bool = true, extra: [String: String] = [:]) throws -> [String: Any] {
            let result = try DevelopmentIO.command("/usr/bin/sandbox-exec", ["-f", runtimeSandbox.path, relocated.path] + arguments + ["--json", "--non-interactive"], directory: standalone, environment: environment.merging(extra, uniquingKeysWith: { _, new in new }), check: false)
            try DevelopmentIO.write(result.output, evidence.appendingPathComponent(name + ".stdout.json"))
            try DevelopmentIO.write(result.error, evidence.appendingPathComponent(name + ".stderr.txt"))
            let value = try DevelopmentIO.object(result.output)
            try DevelopmentIO.require(value["ok"] as? Bool == expected && (result.status == 0) == expected, "Unexpected offline result for \(name)")
            results.append(["name": name, "exitCode": result.status, "ok": expected])
            return value
        }
        func previewAds(_ name: String, extra: [String: String] = [:]) throws {
            let envelope = try run(name, ["init", "--goal", "apple-ads", "--no-probe"], extra: extra)
            let data = envelope["data"] as? [String: Any]
            let setup = data?["setup"] as? [String: Any]
            let action = setup?["nextAction"] as? [String: Any]
            let questions = action?["questions"] as? [[String: Any]]
            try DevelopmentIO.require(setup?["goal"] as? String == "apple-ads"
                && setup?["status"] as? String == "needs_answer" && action?["kind"] as? String == "answer"
                && questions?.first?["id"] as? String == "ads_key"
                && questions?.first?["options"] as? [String] == ["generate"]
                && data?["configurationWritten"] as? Bool == false && data?["secretsWritten"] as? Bool == false,
                "Optional Ads setup must preview its own key choice before any write")
        }
        _ = try run("version", ["version"])
        let summary = try run("api-summary", ["api", "summary"])
        let data = summary["data"] as? [String: Any] ?? [:]
        try DevelopmentIO.require(data["credentialAccess"] as? Bool == false && data["networkRequests"] as? Bool == false, "Catalog claims external access")
        _ = try run("commands-release", ["commands", "--path", "release"])
        _ = try run("guide-testflight", ["guide", "--topic", "testflight"])
        _ = try run("guide-aso", ["guide", "--topic", "aso"])
        try previewAds("ads-first-use")
        let unconfigured = try run("no-registry", ["projects", "list"])
        let listing = unconfigured["data"] as? [String: Any]
        try DevelopmentIO.require((listing?["items"] as? [Any])?.isEmpty == true && (listing?["hint"] as? String)?.contains("pellar init") == true,
                                  "First use must return an empty project list and setup instructions")
        let registry = evidence.appendingPathComponent("registry")
        let descriptor: [String: Any] = ["schemaVersion": "pellar/1.0.0", "id": "sample-app", "repository": ["host": "github.com", "path": "example-owner/sample-app"],
            "xcode": ["kind": "project", "path": "SampleApp.xcodeproj", "scheme": "SampleApp", "configuration": "Release"],
            "expectedBundleIdentifier": "com.example.SampleApp", "expectedTeamID": "EXAMPLE123", "sourcePolicy": "AGENTS.md", "releaseEnabled": false]
        try DevelopmentIO.write(DevelopmentIO.json(descriptor), registry.appendingPathComponent("sample-app.json"))
        _ = try run("synthetic-registry", ["projects", "list", "--registry-directory", registry.path])
        _ = try run("synthetic-project", ["projects", "show", "sample-app", "--registry-directory", registry.path])
        let setup = try run("empty-init", ["init", "--no-probe"])
        let setupData = setup["data"] as? [String: Any] ?? [:]
        let configURL = home.appendingPathComponent(".config/pellar/config.json")
        _ = try setupProgress(setupData, stage: "credentials", status: "needs_answer", action: "answer")
        try DevelopmentIO.require(setupData["configurationWritten"] as? Bool == false && setupData["secretsWritten"] as? Bool == false && !FileManager.default.fileExists(atPath: configURL.path), "Unconfigured init must report missing setup without writing configuration")
        let key = home.appendingPathComponent(".appstoreconnect/private_keys/AuthKey_SYNTHKEY01.p8")
        let synthetic = Data("synthetic onboarding fixture; not a private key".utf8)
        try DevelopmentIO.write(synthetic, key)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: key.path)
        let onboarding = try run("synthetic-init", ["init", "--no-probe", "--answer", "issuer_SYNTHKEY01=11111111-2222-4333-8444-555555555555", "--answer", "name_SYNTHKEY01=offline-fixture"])
        let onboardingData = onboarding["data"] as? [String: Any] ?? [:]
        let onboardingProgress = try setupProgress(onboardingData, stage: "verification", status: "ready", action: "run")
        try DevelopmentIO.require(onboardingData["configurationWritten"] as? Bool == true && onboardingData["secretsWritten"] as? Bool == false && (onboardingProgress["notValidated"] as? [String])?.contains("online_verification") == true, "Synthetic init must save local facts without claiming online verification")
        let next = onboardingProgress["nextAction"] as? [String: Any] ?? [:]
        let verificationCommand = next["command"] as? [String] ?? []
        try DevelopmentIO.require(Array(verificationCommand.prefix(2)) == ["pellar", "doctor"], "Init must continue with read-only doctor verification")
        let configBefore = try DevelopmentIO.read(configURL)
        try DevelopmentIO.require((try FileManager.default.attributesOfItem(atPath: configURL.path))[.posixPermissions] as? Int == 0o600, "New configuration is not private")
        let repeated = try run("repeat-init", ["init", "--no-probe"])
        let repeatedData = repeated["data"] as? [String: Any] ?? [:]
        _ = try setupProgress(repeatedData, stage: "verification", status: "ready", action: "run")
        try DevelopmentIO.require(repeatedData["configurationWritten"] as? Bool == false && repeatedData["secretsWritten"] as? Bool == false && (try DevelopmentIO.read(configURL)) == configBefore, "Configured init must skip answered questions and preserve configuration")
        let verification = try run("synthetic-doctor", ["doctor", "--goal", "configure", "--no-probe"])
        let verificationData = verification["data"] as? [String: Any] ?? [:]
        let verificationProgress = try setupProgress(verificationData, stage: "verification", status: "unknown", action: "blocked")
        let checks = verificationProgress["checks"] as? [[String: Any]] ?? []
        for id in ["credentials", "connectivity"] {
            try DevelopmentIO.require(checks.first { $0["id"] as? String == id }?["status"] as? String == "unknown", "No-probe verification must retain unknown \(id)")
        }
        let keyDirectory = key.deletingLastPathComponent()
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: keyDirectory.path)
        let unsafe = try run("ads-directory-permissions", ["init", "--goal", "apple-ads", "--no-probe"], expected: false)
        let details = (unsafe["error"] as? [String: Any])?["details"] as? [String: Any]
        let blocked = (details?["setup"] as? [String: Any])?["nextAction"] as? [String: Any]
        let reason = blocked?["reason"] as? String ?? ""
        try DevelopmentIO.require(blocked?["kind"] as? String == "blocked" && reason.contains(keyDirectory.path)
            && reason.contains("chmod 700"), "Ads onboarding must explain unsafe directory permissions before asking")
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: keyDirectory.path)
        try previewAds("ads-after-asc")
        let legacy = home.appendingPathComponent(".config/pellar/apple-ads")
        try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: true)
        try previewAds("ads-empty-legacy")
        let linkedHome = evidence.appendingPathComponent("linked-home")
        let dotfiles = linkedHome.appendingPathComponent("dotfiles")
        try FileManager.default.createDirectory(at: dotfiles, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: linkedHome.appendingPathComponent(".config"), withDestinationURL: dotfiles)
        try previewAds("ads-linked-config", extra: ["HOME": linkedHome.path, "CFFIXED_USER_HOME": linkedHome.path])
        let profiles = try run("synthetic-profiles", ["profiles", "list"])
        try DevelopmentIO.require(!(String(decoding: try DevelopmentIO.json(profiles), as: UTF8.self).contains(String(decoding: synthetic, as: UTF8.self))) && (try DevelopmentIO.read(configURL)) == configBefore && (try DevelopmentIO.read(key)) == synthetic, "Discovery changed configuration or exposed fixture key bytes")
        let request = evidence.appendingPathComponent("request.json")
        let input: [String: Any] = ["operationID": "webhooks_updateInstance", "path": ["id": "synthetic-hook"], "body": ["data": ["type": "webhooks", "id": "synthetic-hook", "attributes": ["name": "Synthetic offline fixture"]]]]
        try DevelopmentIO.write(DevelopmentIO.json(input), request)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: request.path)
        _ = try run("api-list", ["api", "list", "--limit", "1"])
        let schemaUnavailable = try run("schema-without-cache", ["api", "validate", "--input", request.path], expected: false)
        try DevelopmentIO.require((schemaUnavailable["error"] as? [String: Any])?["code"] as? String == "configuration_error",
            "Schema-dependent validation must report a missing or unavailable specification under network denial")
        try DevelopmentIO.require(try FileManager.default.contentsOfDirectory(atPath: standalone.path) == ["pellar"], "Standalone runtime created an installation dependency")
        let report: [String: Any] = ["scope": "same-Mac sandboxed offline runtime; not new-machine acceptance", "binarySHA256": try DevelopmentIO.hash(DevelopmentIO.read(relocated, maximum: 256 * 1024 * 1024)), "networkDenied": true, "privateReadPathsDenied": deniedPaths, "newEmptyHome": true, "singleExecutable": true, "originalBuildDirectoryDenied": try DevelopmentIO.canonicalPath(binary.deletingLastPathComponent()), "pythonAvailableOnPATH": false, "realASC": false, "realKeychainValues": false, "realCredentials": false, "checks": results]
        try DevelopmentIO.write(DevelopmentIO.json(report), evidence.appendingPathComponent("report.json"))
    }
}
