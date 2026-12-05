import Foundation
import PellarDevelopment

@main
struct Main {
    private static let defaultRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    static func main() {
        do {
            let arguments = CommandLine.arguments.dropFirst()
            guard let command = arguments.first else {
                throw DevelopmentError("Usage: swift run pellar-dev catalog|pinned-schema|check|upstream|package|verify|homebrew|offline|rehearse|network-control [options]")
            }
            try run(command, arguments.dropFirst())
        } catch {
            FileHandle.standardError.write(Data("\(error)\n".utf8))
            exit(1)
        }
    }

    private static func run(_ command: String, _ arguments: ArraySlice<String>) throws {
        switch command {
        case "catalog":
            let options = try Options(arguments, paths: ["--root", "--spec-path"], flags: ["--check", "--download"])
            try CatalogGenerator(root: options.root).run(check: options.has("--check"), specPath: options.path("--spec-path"),
                download: options.has("--download"))
            print("Official catalog and embedded Swift resources are current")
        case "pinned-schema":
            let options = try Options(arguments, paths: ["--root", "--spec-path", "--spec-output"])
            guard let input = options.path("--spec-path"), let output = options.path("--spec-output") else {
                throw DevelopmentError("pinned-schema requires --spec-path and --spec-output")
            }
            try CatalogGenerator(root: options.root).writePinnedSpecification(from: input, to: output)
        case "upstream":
            let options = try Options(arguments, paths: ["--root", "--output-directory", "--spec-path", "--help-html", "--release-feed"],
                flags: ["--prepare"])
            guard let output = options.path("--output-directory") else {
                throw DevelopmentError("upstream requires --output-directory")
            }
            try AppleUpstream.run(root: options.root, output: output, spec: options.path("--spec-path"),
                help: options.path("--help-html"), releases: options.path("--release-feed"), prepare: options.has("--prepare"))
            print("Upstream report: \(output.appendingPathComponent("report.json").path)")
        case "check":
            let options = try Options(arguments, paths: ["--root"])
            try DevelopmentChecks.run(root: options.root)
            print("Pellar layout and documentation check passed")
        case "package":
            let options = try Options(arguments, paths: ["--root", "--scratch-path", "--output-directory"])
            guard let scratch = options.path("--scratch-path"), let output = options.path("--output-directory") else {
                throw DevelopmentError("package requires --scratch-path and --output-directory")
            }
            try DistributionBuilder(root: options.root).run(scratch: scratch, output: output)
            print("Built distribution: \(output.path)")
        case "verify":
            let options = try Options(arguments, paths: ["--distribution"])
            guard let path = options.path("--distribution") else { throw DevelopmentError("verify requires --distribution") }
            try DistributionBuilder.verify(distribution: path)
            print("Verified distribution")
        case "homebrew":
            let options = try Options(arguments, paths: ["--distribution", "--formula-output"], text: ["--archive-base-url"])
            guard let path = options.path("--distribution"), let output = options.path("--formula-output") else {
                throw DevelopmentError("homebrew requires --distribution and --formula-output")
            }
            try HomebrewFormula.write(distribution: path, output: output, archiveBaseURL: options.value("--archive-base-url"))
            print("Generated formula: \(output.path)")
        case "offline":
            let options = try Options(arguments, paths: ["--binary", "--evidence-directory"], repeatablePath: "--deny-read")
            guard let binary = options.path("--binary"), let evidence = options.path("--evidence-directory") else {
                throw DevelopmentError("offline requires --binary and --evidence-directory")
            }
            let caller = ProcessInfo.processInfo.environment["HOME"] ?? ""
            let denied = caller.hasPrefix("/") ? OfflineVerifier.credentialPaths(home: caller) : []
            try OfflineVerifier.run(binary: binary, evidence: evidence, deniedPaths: denied + options.all("--deny-read"),
                verifierExecutable: URL(fileURLWithPath: CommandLine.arguments[0]))
            print("Offline evidence: \(evidence.path)")
        case "rehearse":
            let options = try Options(arguments, paths: ["--root", "--output-directory", "--brew"],
                text: ["--commit", "--source-author-name", "--source-author-email", "--signing-identity"])
            guard let commit = options.value("--commit"), let output = options.path("--output-directory"),
                  let authorName = options.value("--source-author-name"), let authorEmail = options.value("--source-author-email") else {
                throw DevelopmentError("rehearse requires --commit, --output-directory, --source-author-name and --source-author-email; --root, --brew and --signing-identity are optional")
            }
            let author = try ReleaseRehearsal.SourceAuthor(name: authorName, email: authorEmail)
            let signingIdentity = options.value("--signing-identity")
            try ReleaseRehearsal.run(root: options.root, commit: commit, output: output, author: author,
                brew: options.path("--brew"), verifier: URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath(),
                signingIdentity: signingIdentity)
            let report = signingIdentity == nil ? ReleaseRehearsal.reportName : ReleaseRehearsal.pendingSignedReportName
            print("Private rehearsal evidence: \(output.appendingPathComponent(report).path)")
        case "network-control":
            guard arguments.isEmpty else { throw DevelopmentError("network-control takes no options") }
            try OfflineVerifier.networkControl()
        default:
            throw DevelopmentError("Unknown development command: \(command)")
        }
    }

    private struct Options {
        private var values: [String: [String]] = [:]
        var root: URL { path("--root") ?? Main.defaultRoot }

        init(_ arguments: ArraySlice<String>, paths: Set<String>, text: Set<String> = [],
             flags: Set<String> = [], repeatablePath: String? = nil) throws {
            var remaining = arguments
            while let option = remaining.popFirst() {
                let isPath = paths.contains(option) || option == repeatablePath
                guard isPath || text.contains(option) || flags.contains(option) else {
                    throw DevelopmentError("Unknown option for this command: \(option)")
                }
                guard values[option] == nil || option == repeatablePath else {
                    throw DevelopmentError("Repeated option: \(option)")
                }
                if flags.contains(option) {
                    values[option] = []
                    continue
                }
                guard let value = remaining.popFirst(), !value.hasPrefix("--") else {
                    throw DevelopmentError("\(option) requires a value")
                }
                guard !isPath || value.hasPrefix("/") else {
                    throw DevelopmentError("\(option) requires an absolute path")
                }
                values[option, default: []].append(value)
            }
        }

        func has(_ key: String) -> Bool { values[key] != nil }
        func value(_ key: String) -> String? { values[key]?.first }
        func all(_ key: String) -> [String] { values[key, default: []] }
        func path(_ key: String) -> URL? { value(key).map { URL(fileURLWithPath: $0) } }
    }
}
