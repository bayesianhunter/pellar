import Foundation
import PellarASC
import PellarCore

public enum SentrySetupProbe {
    public static func verify(
        _ requirement: ReleasePlan.CrashSymbolsRequirement,
        loader: @Sendable (String) async throws -> Data = SentryCrashSymbolLookup.loadKeychain,
        fetch: SentryCrashSymbolLookup.Fetch = SentryCrashSymbolLookup.fetchRefusingRedirects()
    ) async throws {
        guard requirement.issues.isEmpty else {
            throw OpsError(code: .configurationError, message: "Invalid Sentry setup destination.")
        }
        let bytes = try await loader(requirement.keychainService)
        if let raw = String(data: bytes, encoding: .utf8) { OpsContext.current.secretVault.registerSensitive(raw) }
        guard let token = String(data: bytes, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !token.isEmpty else {
            throw OpsError(code: .configurationError, message: "The Sentry Keychain token is empty or invalid.")
        }
        OpsContext.current.secretVault.registerSensitive(token)
        var url = URLComponents(string: requirement.regionURL)!
        url.path = "/api/0/projects/\(requirement.organization)/\(requirement.project)/files/dsyms/"
        url.queryItems = [.init(name: "per_page", value: "1")]
        var request = URLRequest(url: url.url!)
        request.httpMethod = "GET"
        request.timeoutInterval = 30
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await fetch(request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            throw SentryCrashSymbolLookup.httpError(status: status, project: requirement.projectReference)
        }
        guard data.count <= 1_048_576,
              (try? JSONSerialization.jsonObject(with: data)) is [[String: Any]] else {
            throw OpsError(code: .remoteStateError, message: "Sentry returned an invalid debug-file list during setup.")
        }
    }
}
