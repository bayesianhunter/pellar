import PellarCore
import Foundation

/// The pure decisions behind `plan scaffold`, kept apart from its I/O so the
/// ones that would fail silently are directly testable.
enum PlanScaffoldSupport {
    struct GroupCandidate: Equatable, Sendable {
        let id: String
        let isInternal: Bool?
        let hasAccessToAllBuilds: Bool?

        init(id: String, isInternal: Bool?, hasAccessToAllBuilds: Bool?) {
            self.id = id
            self.isInternal = isInternal
            self.hasAccessToAllBuilds = hasAccessToAllBuilds
        }
    }

    struct ResolvedGroup: Equatable, Sendable {
        let id: String
        let audience: String
        let distribution: String
    }

    struct LocaleFile: Equatable, Sendable {
        let locale: String
        let path: String
    }

    static func nextBuildNumber(fromRemoteVersions versions: [String?]) throws -> String {
        let present = versions.compactMap { $0 }.filter { !$0.isEmpty }
        guard !present.isEmpty else { return "1" }
        // Skipping a non-integer build would yield a number App Store Connect
        // rejects at upload, after a full archive and export.
        let unparsable = present.filter { Int($0) == nil }
        guard unparsable.isEmpty else {
            throw OpsError(
                code: .remoteStateError,
                message: """
                    App Store Connect reports non-integer build versions in this train \
                    (\(unparsable.sorted().joined(separator: ", "))), so the next build \
                    number cannot be derived by increment. Supply the intended build \
                    explicitly.
                    """
            )
        }
        guard let highest = present.compactMap(Int.init).max() else {
            throw OpsError(
                code: .remoteStateError,
                message: "Could not derive the next build number for this train."
            )
        }
        guard highest >= 0, highest < Int.max else { throw OpsError(code: .remoteStateError, message: "Build number cannot be incremented safely.") }
        return String(highest + 1)
    }

    /// An ambiguous group must never be downgraded to `external`/`manual`: that
    /// shape passes plan validation and fails at distribution, after upload.
    static func resolveGroups(
        candidates: [GroupCandidate],
        requested: [String],
        betaReviewSubmitted: Bool
    ) throws -> [ResolvedGroup] {
        var resolved: [ResolvedGroup] = []
        var rejected: [String: String] = [:]
        for candidate in candidates {
            let status = BetaGroupEligibility.classify(
                isInternalGroup: candidate.isInternal,
                hasAccessToAllBuilds: candidate.hasAccessToAllBuilds
            )
            guard case .eligible(let audience, let distribution) = status else {
                rejected[candidate.id] = status.planBlocker ?? status.planEligibility
                continue
            }
            if audience == "external" && !betaReviewSubmitted {
                rejected[candidate.id] = "external_group_requires_beta_review_submit"
                continue
            }
            if !requested.isEmpty && !requested.contains(candidate.id) { continue }
            resolved.append(
                ResolvedGroup(id: candidate.id, audience: audience, distribution: distribution)
            )
        }
        let missing = requested.filter { id in !resolved.contains { $0.id == id } }
        guard missing.isEmpty else {
            let reasons = missing.sorted().map { id in
                "\(id) (\(rejected[id] ?? "not_found_for_this_app"))"
            }
            throw OpsError(
                code: .usageError,
                message: """
                    Requested group IDs cannot enter a plan: \
                    \(reasons.joined(separator: ", ")). Use \
                    `beta-groups list --app <appId>` to see each group's planEligibility.
                    """
            )
        }
        if requested.isEmpty && resolved.contains(where: { $0.audience == "external" }) {
            throw OpsError(
                code: .usageError,
                message: "External TestFlight groups require explicit --group IDs. Resolve the intended targets with beta-groups list; do not select all eligible external groups by default."
            )
        }
        return resolved.sorted { $0.id < $1.id }
    }

    /// Parses `<locale>=<absolute path>` pairs. The copy comes from a file, not
    /// argv, so multi-line text survives byte for byte.
    static func parseWhatToTest(_ raw: [String]) throws -> [LocaleFile] {
        var entries: [LocaleFile] = []
        for value in raw {
            guard let separator = value.firstIndex(of: "=") else {
                throw OpsError(
                    code: .usageError,
                    message: "--what-to-test must be <locale>=<absolute file path>: \(value)"
                )
            }
            let locale = String(value[value.startIndex..<separator])
            let path = String(value[value.index(after: separator)...])
            guard !locale.isEmpty,
                  locale.trimmingCharacters(in: .whitespacesAndNewlines) == locale,
                  path.hasPrefix("/")
            else {
                throw OpsError(
                    code: .usageError,
                    message: "--what-to-test must be <locale>=<absolute file path>: \(value)"
                )
            }
            entries.append(LocaleFile(locale: locale, path: path))
        }
        guard Set(entries.map(\.locale)).count == entries.count else {
            throw OpsError(code: .usageError, message: "--what-to-test locales must be unique.")
        }
        return entries.sorted { $0.locale < $1.locale }
    }

    static func exportOptions(teamID: String) -> [String: Any] {
        [
            "method": "app-store-connect",
            "teamID": teamID,
            "signingStyle": "automatic",
            "uploadSymbols": true,
            // The separately authorized upload step owns the transfer.
            "destination": "export",
            // Xcode must never rewrite the build number the plan binds.
            "manageAppVersionAndBuildNumber": false,
        ]
    }
}
