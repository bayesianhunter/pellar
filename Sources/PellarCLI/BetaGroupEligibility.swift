import PellarASC
import PellarCore

/// `beta-groups list` and `plan scaffold` must classify identically: an ambiguous group
/// must never become a plan-valid `external`/`manual` group that fails at distribution.
enum BetaGroupEligibility {
    enum Status: Equatable, Sendable {
        /// Audience and distribution are unambiguous and the official write supports this shape.
        case eligible(audience: String, distribution: String)
        /// A real shape Apple returns that the official build relationship write rejects.
        case unsupported(blocker: String)
        /// Missing identity/distribution attributes, or an external group claiming all builds.
        case unknown(blocker: String)

        var planEligibility: String {
            switch self {
            case .eligible: "eligible"
            case .unsupported: "unsupported"
            case .unknown: "unknown"
            }
        }

        var planBlocker: String? {
            switch self {
            case .eligible: nil
            case .unsupported(let blocker), .unknown(let blocker): blocker
            }
        }

        var audience: String? {
            if case .eligible(let audience, _) = self { return audience }
            return nil
        }

        var distribution: String? {
            if case .eligible(_, let distribution) = self { return distribution }
            return nil
        }
    }

    static func classify(
        isInternalGroup: Bool?,
        hasAccessToAllBuilds: Bool?
    ) -> Status {
        switch (isInternalGroup, hasAccessToAllBuilds) {
        case (.some(true), .some(true)):
            return .eligible(audience: "internal", distribution: "automatic")
        case (.some(false), .some(false)), (.some(false), .none):
            // ASC omits hasAccessToAllBuilds for real external groups; those
            // still use the manual build relationship.
            return .eligible(audience: "external", distribution: "manual")
        case (.some(true), .some(false)):
            // The official API rejects manual build association for internal groups.
            return .unsupported(blocker: "unsupported_internal_manual_assignment")
        default:
            return .unknown(blocker: "ambiguous_official_group_attributes")
        }
    }

    static func classify(_ group: ASCBetaGroupResource) -> Status {
        classify(
            isInternalGroup: group.attributes?.isInternalGroup,
            hasAccessToAllBuilds: group.attributes?.hasAccessToAllBuilds
        )
    }

    /// Reported even for ineligible groups, so the list shows what Apple returned.
    static func observedAudience(isInternalGroup: Bool?) -> String? {
        isInternalGroup.map { $0 ? "internal" : "external" }
    }
}
