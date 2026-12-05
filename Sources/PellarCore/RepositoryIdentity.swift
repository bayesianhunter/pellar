import Darwin
import Foundation

public struct RepositoryIdentity: Codable, Equatable, Sendable {
    public enum Transport: String, Codable, Sendable { case https, ssh }

    public struct Endpoint: Codable, Equatable, Sendable {
        public let transport: Transport
        public let port: Int

        public init(transport: Transport, port: Int) { self.transport = transport; self.port = port }

        public init(from decoder: Decoder) throws {
            let fields = try decoder.singleValueContainer().decode([String: JSONValue].self)
            guard Set(fields.keys) == ["transport", "port"],
                  case .string(let raw)? = fields["transport"], let transport = Transport(rawValue: raw),
                  case .int(let port)? = fields["port"] else { throw RepositoryIdentity.invalid() }
            self.init(transport: transport, port: port)
        }
    }

    public let host: String
    public let path: String
    public let endpoint: Endpoint?

    public init(host: String, path: String, endpoint: Endpoint? = nil) throws {
        self.host = host; self.path = path; self.endpoint = endpoint
        _ = try validated()
    }

    public func validated() throws -> Self {
        guard try Self.canonicalHost(host) == host else { throw Self.invalid() }
        let segments = path.split(separator: "/", omittingEmptySubsequences: false)
        // Bitbucket Server personal repositories live under `~user`, after `scm/` in HTTPS remotes.
        let personal = segments.first == "scm" && segments.count > 1 && segments[1].hasPrefix("~") ? 1 : 0
        guard segments.count >= personal + 2, segments.enumerated().allSatisfy({ index, raw in
            let segment = index == personal && raw.hasPrefix("~") ? raw.dropFirst() : raw
            return !segment.isEmpty && segment != "." && segment != ".." && Self.isName(String(segment))
        }) else { throw Self.invalid() }
        if let endpoint {
            guard (1...65535).contains(endpoint.port), endpoint.port != Self.defaultPort(endpoint.transport) else {
                throw Self.invalid()
            }
        }
        return self
    }

    public var json: JSONValue {
        var fields: [String: JSONValue] = ["host": .string(host), "path": .string(path)]
        if let endpoint {
            fields["endpoint"] = .object(["transport": .string(endpoint.transport.rawValue), "port": .int(endpoint.port)])
        }
        return .object(fields)
    }

    public var display: String {
        let authority = host.contains(":") ? "[\(host)]" : host
        if let endpoint { return "\(endpoint.transport.rawValue)://\(authority):\(endpoint.port)/\(path)" }
        return authority + "/" + path
    }

    public var repositoryName: String { String(path.split(separator: "/").last!) }

    public var githubRepository: String? {
        host == "github.com" && endpoint == nil && path.split(separator: "/").count == 2 ? path : nil
    }

    /// Not a gate: HTTPS remotes may legitimately use alias-shaped hosts.
    public func requireNotSSHAlias(record: String, rebind: String) throws {
        guard let alias = Self.sshAlias(host) else { return }
        throw Self.invalid("The \(record) is bound to SSH config alias host \(host), which Pellar does not resolve. Point the remote at the real host"
            + (alias.map { " (probably \($0))" } ?? "") + " with `git remote set-url origin <url>`, then \(rebind).")
    }

    public static func fromGitRemotes(_ values: [String]) throws -> Self {
        guard !values.isEmpty else { throw invalid("The Git remote has no address.") }
        let identities = try values.map(fromGitRemote)
        guard let first = identities.first, identities.allSatisfy({ $0 == first }) else {
            throw invalid("The Git remote has multiple different repository identities; configure one intended repository before continuing.")
        }
        return first
    }

    public static func fromGitRemote(_ value: String) throws -> Self {
        guard !value.isEmpty, !value.contains(where: { $0.isWhitespace || $0.isNewline || $0 == "\0" }),
              !value.contains("%"), !value.contains("\\"), !value.contains("?"), !value.contains("#") else {
            throw invalid()
        }
        let host: String
        let path: String
        let transport: Transport
        let port: Int?
        if value.contains("://") {
            guard let url = URLComponents(string: value), let scheme = url.scheme?.lowercased(),
                  let parsedTransport = Transport(rawValue: scheme), let parsedHost = url.host,
                  url.password == nil, url.query == nil, url.fragment == nil,
                  url.path.hasPrefix("/"), url.url != nil else { throw invalid() }
            // An HTTPS username (Bitbucket, Azure DevOps) is not part of the repository identity and is dropped.
            if parsedTransport == .ssh, let user = url.user, !isName(user) { throw invalid() }
            if parsedTransport == .https, let user = url.user,
               looksLikeToken(user, namespace: url.path.split(separator: "/").first.map(String.init)) {
                throw invalid("The Git remote URL carries an access token as its username. Remove it with `git remote set-url origin https://<host>/<namespace>/<repository>.git` and let a Git credential helper supply it.")
            }
            host = parsedHost; path = String(url.path.dropFirst()); transport = parsedTransport; port = url.port
        } else {
            let parts = value.split(separator: "@", omittingEmptySubsequences: false)
            guard parts.count <= 2 else { throw invalid() }
            if parts.count == 2, !isName(String(parts[0])) { throw invalid() }
            let address = String(parts.last!)
            let separator: String.Index?
            if address.hasPrefix("["), let closing = address.firstIndex(of: "]") {
                let next = address.index(after: closing)
                separator = next < address.endIndex && address[next] == ":" ? next : nil
            } else { separator = address.firstIndex(of: ":") }
            guard let separator else { throw invalid() }
            host = String(address[..<separator]); path = String(address[address.index(after: separator)...])
            transport = .ssh; port = nil
        }
        var bare = path
        if bare.hasSuffix("/") { bare.removeLast() }
        if bare.hasSuffix(".git") { bare.removeLast(4) }
        let endpoint = port.flatMap { $0 == defaultPort(transport) ? nil : Endpoint(transport: transport, port: $0) }
        if transport == .ssh, !host.contains("."), !host.contains(":"), isName(host) {
            throw aliasError(host.lowercased(), suggestion: nil)
        }
        let canonical = try canonicalHost(host)
        if transport == .ssh { try rejectSSHAlias(canonical) }
        return try Self(host: canonical, path: bare, endpoint: endpoint)
    }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.singleValueContainer().decode([String: JSONValue].self)
        guard Set(fields.keys) == ["host", "path"] || Set(fields.keys) == ["host", "path", "endpoint"],
              case .string(let host)? = fields["host"], case .string(let path)? = fields["path"] else {
            throw Self.invalid()
        }
        let endpoint = try fields["endpoint"].map {
            try JSONDecoder().decode(Endpoint.self, from: CanonicalJSON.data(for: $0))
        }
        try self.init(host: host, path: path, endpoint: endpoint)
    }

    public func encode(to encoder: Encoder) throws {
        _ = try validated()
        var container = encoder.singleValueContainer()
        try container.encode(json)
    }

    private static func canonicalHost(_ raw: String) throws -> String {
        var host = raw.lowercased()
        if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        if host.contains(":") {
            var address = in6_addr()
            guard host.withCString({ inet_pton(AF_INET6, $0, &address) }) == 1 else { throw invalid() }
            var output = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            guard inet_ntop(AF_INET6, &address, &output, socklen_t(INET6_ADDRSTRLEN)) != nil else { throw invalid() }
            return String(decoding: output.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        }
        if host.hasSuffix(".") { host.removeLast() }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard host.utf8.count <= 253, labels.count >= 2,
              labels.allSatisfy({ label in
                  !label.isEmpty && label.utf8.count <= 63 && label.first != "-" && label.last != "-"
                      && label.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
              }) else { throw invalid("A repository needs an explicit DNS host or IP; SSH aliases are not resolved.") }
        if host.allSatisfy({ $0.isNumber || $0 == "." }) {
            var address = in_addr()
            guard host.withCString({ inet_pton(AF_INET, $0, &address) }) == 1 else { throw invalid() }
        }
        return host
    }

    /// Top-level domains never contain a hyphen outside IDNA `xn--`, so a hyphenated final
    /// label is an SSH config `Host` alias such as `github.com-work`.
    private static func rejectSSHAlias(_ host: String) throws {
        if case .some(let suggestion) = sshAlias(host) { throw aliasError(host, suggestion: suggestion) }
    }

    /// `nil` when `host` is not alias-shaped; otherwise the likely real host, if one can be derived.
    private static func sshAlias(_ host: String) -> String?? {
        guard !host.contains(":"), !host.allSatisfy({ $0.isNumber || $0 == "." }) else { return nil }
        let labels = host.split(separator: ".")
        guard let last = labels.last else { return nil }
        if labels.count == 1 { return .some(nil) }
        guard last.contains("-"), !last.hasPrefix("xn--") else { return nil }
        return .some(labels.dropLast().joined(separator: ".") + "." + last.prefix { $0 != "-" })
    }

    private static func aliasError(_ alias: String, suggestion: String?) -> OpsError {
        invalid("SSH host \(alias) looks like an SSH config alias, which Pellar does not resolve. Point the remote at the real host"
            + (suggestion.map { " (probably \($0))" } ?? "")
            + " with `git remote set-url origin <url>`, for example git@<host>:<namespace>/<repository>.git.")
    }

    /// Known forge token prefixes, or 40 or more characters unless the username repeats the
    /// first path segment, as an Azure DevOps organization (up to 50 characters) does.
    private static func looksLikeToken(_ user: String, namespace: String?) -> Bool {
        ["ghp_", "gho_", "ghu_", "ghs_", "ghr_", "github_pat_", "glpat-", "gloas-", "gldt-"].contains { user.hasPrefix($0) }
            || (user.count >= 40 && user != namespace)
    }

    private static func defaultPort(_ transport: Transport) -> Int { transport == .ssh ? 22 : 443 }
    private static func isName(_ value: String) -> Bool {
        !value.isEmpty && value.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "_.-".contains($0)) }
    }
    private static func invalid(_ message: String = "Repository identity requires a canonical host and namespace/repository path from an HTTPS or SSH Git remote; unsupported, password-bearing or ambiguous addresses are rejected.") -> OpsError {
        .init(code: .configurationError, message: message)
    }
}
