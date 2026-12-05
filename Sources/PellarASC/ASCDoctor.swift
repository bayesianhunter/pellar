import PellarCore
import Foundation

/// One diagnostic fact; `detail` is human-oriented free text.
public struct DoctorCheck: Sendable, Equatable {
    public enum Status: String, Sendable {
        case pass
        case fail
        case skipped
    }

    public let id: String
    public let status: Status
    public let detail: String?

    public init(id: String, status: Status, detail: String? = nil) {
        self.id = id
        self.status = status
        self.detail = detail
    }
}

public struct DoctorReport: Sendable {
    public let checks: [DoctorCheck]
    /// A classified failure; nil does not imply skipped checks passed.
    public let failure: OpsError?
    public let observedApp: ASCAppResource?

    public init(checks: [DoctorCheck], failure: OpsError?, observedApp: ASCAppResource? = nil) {
        self.checks = checks
        self.failure = failure
        self.observedApp = observedApp
    }
}

/// App readability and Analytics readability are separate observations.
public enum ASCDoctorScope: Sendable, Equatable {
    /// `pellar`: apps/builds/beta-group reads. Connectivity is the
    /// honest end of the diagnosis.
    case releaseReads
    /// `pellar reports`: additionally probe the Analytics Reports scope for
    /// one app. `nil` means the caller did not pass `--app`, so the check is
    /// reported as `skipped` rather than silently omitted.
    case analyticsReports(appID: String?)
}

/// Shared doctor pipeline used by both executables: credential discovery →
/// local JWT self-check → authenticated reachability probe → (reports only)
/// Analytics Reports scope probe. Each stage only reports what it actually
/// proved — a missing env var is `configuration`, an Apple 401 is
/// `authentication` — and later stages are skipped (not guessed at) once an
/// earlier one fails.
public enum ASCDoctor {
    public static func run(
        flags: ASCCredentialFlags,
        scope: ASCDoctorScope = .releaseReads,
        connectivityAppID: String? = nil,
        expectedBundleIdentifier: String? = nil
    ) async -> DoctorReport {
        var checks: [DoctorCheck] = []
        /// Appended after connectivity resolves; `nil` for `.releaseReads`.
        func analyticsSkipped(_ detail: String) -> DoctorCheck? {
            guard case .analyticsReports = scope else { return nil }
            return DoctorCheck(id: "analytics_access", status: .skipped, detail: detail)
        }

        let analyticsAppID: String?
        if case .analyticsReports(let appID) = scope { analyticsAppID = appID }
        else { analyticsAppID = nil }
        let targetAppID = connectivityAppID ?? analyticsAppID
        if let targetAppID,
           targetAppID.isEmpty || !targetAppID.allSatisfy({ $0.isASCII && $0.isNumber })
            || (analyticsAppID != nil && analyticsAppID != targetAppID) {
            let failure = OpsError(code: .configurationError,
                message: "Doctor requires one consistent numeric target app ID before probing.")
            checks = [DoctorCheck(id: "app_identity", status: .fail, detail: failure.message),
                      DoctorCheck(id: "credentials", status: .skipped), DoctorCheck(id: "jwt", status: .skipped),
                      DoctorCheck(id: "connectivity", status: .skipped)]
            if let check = analyticsSkipped("target app is invalid") { checks.append(check) }
            return DoctorReport(checks: checks, failure: failure)
        }

        let credentials: ASCCredentials
        do {
            credentials = try ASCCredentialsResolver.resolve(flags: flags)
            checks.append(
                DoctorCheck(
                    id: "credentials",
                    status: .pass,
                    detail: "keyKind(\(credentials.kindSource.rawValue): \(credentials.identity.kind.rawValue)) "
                        + (credentials.issuerSource.map { "issuerId(\($0.rawValue)) " } ?? "")
                        + "keyId(\(credentials.keySource.rawValue): \(credentials.identity.keyID)) "
                        + "privateKey(\(credentials.privateKeySource.rawValue): \(credentials.privateKeyPath))"
                )
            )
        } catch {
            let failure = opsError(from: error)
            checks.append(DoctorCheck(id: "credentials", status: .fail, detail: failure.message))
            checks.append(DoctorCheck(id: "jwt", status: .skipped))
            checks.append(DoctorCheck(id: "connectivity", status: .skipped))
            if let check = analyticsSkipped("credentials did not resolve") {
                checks.append(check)
            }
            return DoctorReport(checks: checks, failure: failure)
        }

        let tokenProvider = ASCTokenProvider(credentials: credentials)
        do {
            try tokenProvider.selfCheck()
            checks.append(
                DoctorCheck(
                    id: "jwt",
                    status: .pass,
                    detail: "ES256 sign/verify round trip succeeded (kid \(credentials.identity.keyID))"
                )
            )
        } catch {
            let failure = opsError(from: error)
            checks.append(DoctorCheck(id: "jwt", status: .fail, detail: failure.message))
            checks.append(DoctorCheck(id: "connectivity", status: .skipped))
            if let check = analyticsSkipped("JWT self-check failed") {
                checks.append(check)
            }
            return DoctorReport(checks: checks, failure: failure)
        }

        let client = ASCClient(
            transport: ASCOverrides.transport ?? URLSessionASCTransport(tokenProvider: tokenProvider)
        )
        var observedApp: ASCAppResource?
        do {
            if let targetAppID {
                let app = try await client.getApp(id: targetAppID)
                guard app.id == targetAppID else {
                    throw OpsError(code: .remoteStateError, message: "Doctor received a different app from the exact app read.")
                }
                guard let bundle = app.attributes?.bundleId, !bundle.isEmpty else {
                    throw OpsError(code: .remoteStateError, message: "Exact app read is missing bundle identity.",
                                   details: ["evidenceIncomplete": true])
                }
                if let expectedBundleIdentifier, bundle != expectedBundleIdentifier {
                    throw OpsError(code: .remoteStateError, message: "Exact app read does not match the configured bundle identity.")
                }
                observedApp = app
            } else {
                try await client.probe()
            }
            checks.append(
                DoctorCheck(
                    id: "connectivity",
                    status: .pass,
                    detail: targetAppID.map { "GET /v1/apps/\($0) verified the exact app and bundle identity" }
                        ?? "GET /v1/apps succeeded with the resolved credentials"
                )
            )
        } catch {
            let failure = opsError(from: error)
            checks.append(DoctorCheck(id: "connectivity", status: .fail, detail: failure.message))
            if let check = analyticsSkipped("connectivity probe failed") {
                checks.append(check)
            }
            return DoctorReport(checks: checks, failure: failure)
        }

        guard case .analyticsReports(let appID) = scope else {
            return DoctorReport(checks: checks, failure: nil, observedApp: observedApp)
        }
        guard let appID, !appID.isEmpty else {
            // Not a pass. The one capability this executable exists for is
            // still unproven, and saying so beats an unqualified green.
            checks.append(
                DoctorCheck(
                    id: "analytics_access",
                    status: .skipped,
                    detail: "Analytics Reports access is UNVERIFIED. connectivity only proves "
                        + "GET /v1/apps, which succeeds for keys with no Analytics access. "
                        + "Re-run with --app <appId> to probe "
                        + "GET /v1/apps/<appId>/analyticsReportRequests."
                )
            )
            return DoctorReport(checks: checks, failure: nil, observedApp: observedApp)
        }
        do {
            try await client.probeAnalyticsAccess(appID: appID)
            checks.append(
                DoctorCheck(
                    id: "analytics_access",
                    status: .pass,
                    detail:
                        "GET /v1/apps/\(appID)/analyticsReportRequests succeeded; the key holds "
                        + "Analytics access for this app"
                )
            )
        } catch {
            var failure = opsError(from: error)
            if failure.code == .authorizationError {
                // The known live shape for a key without that role. The fix is
                // an Apple-side key with the role, not a retry.
                let capability = KeyCapability.analyticsReports
                failure = OpsError(
                    code: .authorizationError,
                    message: failure.message + " This read requires app access and one of "
                        + capability.appleRoles.joined(separator: "/") + ". " + capability.remedy,
                    command: failure.command,
                    details: failure.details
                )
            }
            checks.append(
                DoctorCheck(id: "analytics_access", status: .fail, detail: failure.message)
            )
            return DoctorReport(checks: checks, failure: failure, observedApp: observedApp)
        }

        return DoctorReport(checks: checks, failure: nil, observedApp: observedApp)
    }

    private static func opsError(from error: any Error) -> OpsError {
        error as? OpsError
            ?? OpsError(code: .internalError, message: "Unexpected doctor failure: \(error.localizedDescription)")
    }
}
