import Foundation
import PellarCore
import PellarExecution

struct InitProjectCandidate: Equatable {
    let kind: XcodeContainer.Kind
    let path: String
    let scheme: String
    let configuration: String
    let identity: XcodeIdentity

    var answer: String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._/"))
        return [kind.rawValue, path, scheme, configuration]
            .map { $0.addingPercentEncoding(withAllowedCharacters: allowed)! }.joined(separator: "|")
    }

    var json: JSONValue {
        .object(["answer": .string(answer), "kind": .string(kind.rawValue), "path": .string(path),
                 "scheme": .string(scheme), "configuration": .string(configuration),
                 "bundleIdentifier": .string(identity.bundleIdentifier), "teamID": .string(identity.teamID)])
    }
}

struct InitProjectDiscovery {
    let candidates: [InitProjectCandidate]
    let rejected: [String]

    var json: JSONValue {
        .object(["candidates": .array(candidates.map(\.json)), "rejected": .array(rejected.map(JSONValue.string))])
    }

    func select(answer: String?) throws -> InitProjectCandidate? {
        if let answer {
            guard let candidate = candidates.first(where: { $0.answer == answer }) else {
                throw OpsError(code: .usageError, message: "xcode_candidate must be one of the verified candidate answers returned by init.")
            }
            return candidate
        }
        guard !candidates.isEmpty else {
            throw OpsError(code: .configurationError, message: noCandidateMessage, details: ["projectDiscovery": json])
        }
        return candidates.count == 1 ? candidates[0] : nil
    }

    /// Leads with the first actual rejection, so the cause is not buried in the details.
    private var noCandidateMessage: String {
        guard let first = rejected.first else {
            return "No Xcode project or workspace was found in the checkout. Pass the app's Git checkout as --checkout, then retry project configuration."
        }
        let others = switch rejected.count {
        case 1: ""
        case 2: " 1 other candidate was also rejected; error.details.projectDiscovery.rejected lists both."
        default: " \(rejected.count - 1) other candidates were also rejected; error.details.projectDiscovery.rejected lists all."
        }
        return "No verified shared application scheme was found: " + (first.hasSuffix(".") ? first : first + ".") + others
            + " Fix this in Xcode, then retry project configuration."
    }

    var question: InitQuestion {
        .init(id: "xcode_candidate", prompt: "Which verified Xcode container, shared scheme and archive configuration should this project use?",
              options: candidates.map(\.answer))
    }

    static func scan(checkout: String, runner: any CommandRunning,
                     buildProcesses: @escaping @Sendable () -> XcodeBuildProcessSnapshot = { .running() }) async throws -> Self {
        try LocalConfiguration.requireAbsoluteNormalized(checkout, "--checkout")
        let root = URL(fileURLWithPath: checkout, isDirectory: true)
        let containers = try containers(in: root)
        let rootComponents = root.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        var candidates: [InitProjectCandidate] = []
        var rejected: [String] = []
        for url in containers.sorted(by: { $0.path < $1.path }) {
            guard ReleaseProjectDescriptor.isWithinCheckout(url, checkout: root) else {
                rejected.append("\(url.lastPathComponent): Xcode container resolves outside checkout")
                continue
            }
            let path = url.resolvingSymlinksInPath().standardizedFileURL.pathComponents
                .dropFirst(rootComponents.count).joined(separator: "/")
            let kind: XcodeContainer.Kind = url.pathExtension == "xcodeproj" ? .project : .workspace
            var visited = Set<String>()
            let definitions = sharedSchemes(in: url, root: root, visited: &visited)
            if definitions.isEmpty {
                rejected.append("\(path): no shared archive-enabled scheme; mark the app's scheme Shared in Xcode's Manage Schemes")
            }
            for scheme in definitions.keys.sorted() {
                guard let configurations = definitions[scheme], configurations.count == 1,
                      let configuration = configurations.first else {
                    rejected.append("\(path): shared scheme \(scheme) has multiple shared definitions")
                    continue
                }
                do {
                    let identity = try await XcodeBuildIdentityProbe(runner: runner, projectDirectory: checkout,
                        container: .init(kind: kind, path: url.path), scheme: scheme, configuration: configuration,
                        buildProcesses: buildProcesses).identity()
                    candidates.append(.init(kind: kind, path: path, scheme: scheme, configuration: configuration, identity: identity))
                } catch {
                    let details = (error as? OpsError)?.details
                    if error is CancellationError || details?["xcodeDiscoveryBlocked"] == .bool(true) { throw error }
                    if case .string(let reason)? = details?["xcodeProbeReason"] {
                        rejected.append("\(path): \(scheme) [\(configuration)]: \(reason)")
                    } else {
                        rejected.append("\(path): \(scheme) [\(configuration)] could not verify a single application build identity")
                    }
                }
            }
        }
        return .init(candidates: candidates, rejected: rejected)
    }

    private static func containers(in root: URL) throws -> [URL] {
        guard let enumerator = FileManager.default.enumerator(at: root,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: [.skipsHiddenFiles]) else {
            throw OpsError(code: .configurationError, message: "Cannot inspect --checkout for Xcode containers.")
        }
        var containers: [URL] = []
        for case let url as URL in enumerator {
            let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            if values.isSymbolicLink == true || ["node_modules", "Pods", "Carthage"].contains(url.lastPathComponent) {
                enumerator.skipDescendants()
                continue
            }
            guard values.isDirectory == true else { continue }
            if ["xcodeproj", "xcworkspace"].contains(url.pathExtension) {
                containers.append(url)
                enumerator.skipDescendants()
            }
        }
        return containers
    }

    private static func sharedSchemes(in container: URL, root: URL, visited: inout Set<String>) -> [String: [String]] {
        let real = container.resolvingSymlinksInPath().standardizedFileURL
        guard ReleaseProjectDescriptor.isWithinCheckout(real, checkout: root), visited.insert(real.path).inserted else { return [:] }
        var result: [String: [String]] = [:]
        let directory = container.appendingPathComponent("xcshareddata/xcschemes")
        for file in (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [] {
            guard file.pathExtension == "xcscheme",
                  ReleaseProjectDescriptor.isWithinCheckout(file, checkout: root),
                  let data = try? Data(contentsOf: file) else { continue }
            let reader = InitSchemeReader()
            let parser = XMLParser(data: data)
            parser.delegate = reader
            guard parser.parse(), reader.archivesApplication, let configuration = reader.configuration,
                  !configuration.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            result[file.deletingPathExtension().lastPathComponent, default: []].append(configuration)
        }
        let workspaceData = container.appendingPathComponent("contents.xcworkspacedata")
        if container.pathExtension == "xcworkspace", ReleaseProjectDescriptor.isWithinCheckout(workspaceData, checkout: root),
           let data = try? Data(contentsOf: workspaceData) {
            let reader = InitWorkspaceReader(base: container.deletingLastPathComponent(), container: container)
            let parser = XMLParser(data: data)
            parser.delegate = reader
            if parser.parse() {
                for reference in reader.references {
                    for (scheme, configurations) in sharedSchemes(in: reference, root: root, visited: &visited) {
                        result[scheme, default: []].append(contentsOf: configurations)
                    }
                }
            }
        }
        return result
    }
}

private final class InitSchemeReader: NSObject, XMLParserDelegate {
    var configuration: String?
    var archivesApplication = false

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String]) {
        if elementName == "ArchiveAction" { configuration = attributeDict["buildConfiguration"] }
        if elementName == "BuildActionEntry", attributeDict["buildForArchiving"] == "YES" { archivesApplication = true }
    }
}

private final class InitWorkspaceReader: NSObject, XMLParserDelegate {
    let base: URL
    let container: URL
    var groups: [URL] = []
    var references: [URL] = []

    init(base: URL, container: URL) { self.base = base; self.container = container }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String]) {
        guard elementName == "Group" || elementName == "FileRef" else { return }
        let parent = groups.last ?? base
        let location = attributeDict["location"] ?? "group:"
        guard let colon = location.firstIndex(of: ":") else { parser.abortParsing(); return }
        let prefix = String(location[..<colon]), path = String(location[location.index(after: colon)...])
        let resolved: URL
        switch prefix {
        case "group": resolved = parent.appendingPathComponent(path)
        case "container": resolved = base.appendingPathComponent(path)
        case "absolute": resolved = URL(fileURLWithPath: path)
        case "self": resolved = container.appendingPathComponent(path)
        default: parser.abortParsing(); return
        }
        if elementName == "Group" { groups.append(resolved.standardizedFileURL) }
        else if ["xcodeproj", "xcworkspace"].contains(resolved.pathExtension) { references.append(resolved.standardizedFileURL) }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        if elementName == "Group" { _ = groups.popLast() }
    }
}
