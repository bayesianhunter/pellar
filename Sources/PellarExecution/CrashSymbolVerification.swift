import PellarASC
import PellarCore
import Foundation

public protocol CrashSymbolLookup: Sendable {
    func hasDebugFile(debugID: String) async throws -> Bool
}

public enum CrashSymbolVerification: Equatable, Sendable {
    case complete(debugIDs: [String])
    /// `missing` names each absent UUID with the dSYM it came from.
    case missing(debugIDs: [String], missing: [String])
}

public protocol CrashSymbolVerifying: Sendable {
    func verify(
        plan: ReleasePlan,
        requirement: ReleasePlan.CrashSymbolsRequirement
    ) async throws -> CrashSymbolVerification
}

/// Multi-architecture dSYMs contribute one UUID per slice, and each is gated.
public struct ArchiveCrashSymbolVerifier: CrashSymbolVerifying, Sendable {
    public typealias LookupFactory = @Sendable (ReleasePlan.CrashSymbolsRequirement) async throws
        -> any CrashSymbolLookup

    private let runner: any CommandRunning
    private let lookupFactory: LookupFactory

    public init(
        runner: any CommandRunning,
        lookupFactory: @escaping LookupFactory = { try await SentryCrashSymbolLookup(requirement: $0) }
    ) {
        self.runner = runner
        self.lookupFactory = lookupFactory
    }

    public func verify(
        plan: ReleasePlan,
        requirement: ReleasePlan.CrashSymbolsRequirement
    ) async throws -> CrashSymbolVerification {
        let sources = try await debugIDs(archivePath: plan.archive.path)
        let lookup = try await lookupFactory(requirement)
        var missing: [String] = []
        var lookupFailure: (any Error)?
        for (debugID, dSYM) in sources.sorted(by: { $0.key < $1.key }) {
            do {
                if try await !lookup.hasDebugFile(debugID: debugID) {
                    missing.append("\(debugID) (\(dSYM))")
                }
            } catch {
                if Self.isCancellation(error) { throw CancellationError() }
                // Keep the absences already confirmed: they outrank a later
                // lookup failure, which a caller would otherwise read as "nothing new".
                lookupFailure = error
                break
            }
        }
        let all = sources.keys.sorted()
        if !missing.isEmpty { return .missing(debugIDs: all, missing: missing) }
        if let lookupFailure { throw lookupFailure }
        return .complete(debugIDs: all)
    }

    /// `URLSession` surfaces task cancellation as `URLError(.cancelled)` as often
    /// as `CancellationError`.
    static func isCancellation(_ error: any Error) -> Bool {
        error is CancellationError || (error as? URLError)?.code == .cancelled
    }

    /// Lowercased debug UUID → dSYM bundle name.
    func debugIDs(archivePath: String) async throws -> [String: String] {
        let archiveURL = URL(fileURLWithPath: archivePath)
        let dSYMsURL = archiveURL.appendingPathComponent("dSYMs", isDirectory: true)
        let bundles = try FileManager.default.contentsOfDirectory(atPath: dSYMsURL.path)
            .filter { $0.hasSuffix(".dSYM") }
            .sorted()
        var result: [String: String] = [:]
        for bundle in bundles {
            let output = await runner.run(try CommandSpec(
                executable: .absolutePath("/usr/bin/xcrun"),
                arguments: ["dwarfdump", "--uuid", dSYMsURL.appendingPathComponent(bundle).path],
                workingDirectory: archiveURL.deletingLastPathComponent().path,
                outputLimitBytes: 256 * 1_024,
                lineLimitBytes: 16 * 1_024,
                timeoutSeconds: 60
            ))
            let parsed = Self.parseDwarfdumpUUIDs(output.standardOutput)
            guard output.succeeded, !parsed.isEmpty else {
                throw ReleasePlanValidationError(issues: [
                    "could not read debug UUIDs from \(bundle)"
                ])
            }
            for debugID in parsed { result[debugID] = bundle }
        }
        guard !result.isEmpty else {
            throw ReleasePlanValidationError(issues: [
                "archive dSYMs at \(dSYMsURL.path) contain no debug UUIDs"
            ])
        }
        return result
    }

    /// `dwarfdump --uuid` prints `UUID: <UPPERCASE-UUID> (<arch>) <path>` per
    /// slice; providers report lowercase debug IDs.
    static func parseDwarfdumpUUIDs(_ output: String) -> [String] {
        output.split(whereSeparator: \.isNewline).compactMap { line in
            let fields = line.split(separator: " ", maxSplits: 2)
            guard fields.count >= 2, fields[0] == "UUID:",
                  let uuid = UUID(uuidString: String(fields[1]))
            else { return nil }
            return uuid.uuidString.lowercased()
        }
    }
}

/// An `org:ci` token is sufficient. It is registered with the secret vault
/// before any request is built.
public struct SentryCrashSymbolLookup: CrashSymbolLookup, Sendable {
    public typealias Fetch = @Sendable (URLRequest) async throws -> (Data, URLResponse)
    public typealias KeychainLoader = @Sendable (_ service: String) async throws -> Data

    /// The request carries the long-lived org token.
    public static func fetchRefusingRedirects(session: URLSession = StatelessHTTP.session) -> Fetch {
        { try await session.data(for: $0, delegate: RefuseHTTPRedirects.shared) }
    }

    private let requirement: ReleasePlan.CrashSymbolsRequirement
    private let token: String
    private let fetch: Fetch

    public init(
        requirement: ReleasePlan.CrashSymbolsRequirement,
        secretVault: SecretVault = OpsContext.current.secretVault,
        keychainLoader: KeychainLoader = Self.loadKeychain,
        fetch: @escaping Fetch = Self.fetchRefusingRedirects()
    ) async throws {
        let raw = try await keychainLoader(requirement.keychainService)
        guard let token = String(data: raw, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines), !token.isEmpty
        else {
            throw OpsError(
                code: .configurationError,
                message: "Crash-symbol token in Keychain \(requirement.keychainService) is empty or not UTF-8."
            )
        }
        secretVault.registerSensitive(token)
        self.requirement = requirement
        self.token = token
        self.fetch = fetch
    }

    public func hasDebugFile(debugID: String) async throws -> Bool {
        var components = URLComponents(string: requirement.regionURL)
        components?.path = "/api/0/projects/\(requirement.organization)/\(requirement.project)/files/dsyms/"
        components?.queryItems = [URLQueryItem(name: "debug_id", value: debugID)]
        guard let url = components?.url else {
            throw OpsError(code: .configurationError, message: "Crash-symbol lookup URL is invalid.")
        }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 30
        let (data, response) = try await fetch(request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        switch status {
        case 200:
            guard let files = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
                throw OpsError(
                    code: .remoteStateError,
                    message: "Sentry debug-files response for \(requirement.projectReference) is not a JSON array."
                )
            }
            return files.contains { ($0["debugId"] as? String)?.lowercased() == debugID }
        default:
            throw Self.httpError(status: status, project: requirement.projectReference)
        }
    }

    /// Uses ASC's taxonomy (401, 403, else provider fault) plus `httpStatus`, so
    /// the gate can tell a bad token from a failing provider.
    static func httpError(status: Int, project: String) -> OpsError {
        let details: [String: JSONValue] = ["httpStatus": .int(status)]
        switch status {
        case 401:
            return OpsError(
                code: .authenticationError,
                message: "Sentry rejected the crash-symbol token for \(project) (HTTP 401).",
                details: details
            )
        case 403:
            return OpsError(
                code: .authorizationError,
                message: "Sentry denied the crash-symbol token access to \(project) (HTTP 403).",
                details: details
            )
        default:
            return OpsError(
                code: .remoteStateError,
                message: "Sentry debug-files lookup for \(project) returned HTTP \(status).",
                details: details
            )
        }
    }

    public static func loadKeychain(service: String) async throws -> Data {
        try await KeychainSecretReader.shared.read(service: service, account: "pellar")
    }
}
