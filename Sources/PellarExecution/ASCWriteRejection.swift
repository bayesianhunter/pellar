import PellarCore

/// An App Store Connect answer proving a write took no effect: a
/// `NoEffectHTTPStatus.refused` status. A transport error, a 5xx or an
/// undecodable 2xx may have landed. Only `refused` repeats identically. A 409
/// stays repairable whatever its Apple code, because a duplicate of an earlier
/// attempt's object can arrive as an attribute error; the code picks the repair shown.
enum ASCWriteRejection {
    case credentials(status: Int)
    case conflict(codes: [String])
    case refused(status: Int)
    case other(status: Int)

    init?(_ error: Error) {
        guard let ops = error as? OpsError,
              [.authenticationError, .authorizationError, .remoteStateError].contains(ops.code),
              case .int(let status)? = ops.details?["httpStatus"],
              NoEffectHTTPStatus.refused(status)
        else { return nil }
        switch status {
        case 401, 403: self = .credentials(status: status)
        case 409: self = .conflict(codes: Self.appleCodes(ops))
        case 400, 404, 422: self = .refused(status: status)
        default: self = .other(status: status)
        }
    }

    /// The error of a write ASC answered without applying it: a rejection above
    /// or a rate-limited 429 (`NoEffectHTTPStatus.refusedOrRateLimited`).
    static func noEffect(_ error: Error) -> OpsError? {
        guard let ops = error as? OpsError else { return nil }
        if Self(ops) != nil { return ops }
        guard ops.code == .rateLimited, ops.details?["httpStatus"] == .int(429) else { return nil }
        return ops
    }

    var status: Int {
        switch self {
        case .credentials(let status), .refused(let status), .other(let status): status
        case .conflict: 409
        }
    }

    static func appleCodes(_ error: OpsError) -> [String] {
        guard case .array(let rows)? = error.details?["ascDiagnostics"] else { return [] }
        return rows.compactMap { row in
            guard case .object(let fields) = row, case .string(let code)? = fields["code"] else { return nil }
            return code
        }
    }

    /// The repair for a `conflict`, by Apple's error code: a refused related object, refused values, or a
    /// conflict with current state (also when no code was received).
    static func conflictRepair(codes: [String]) -> String {
        if codes.contains(where: { $0.hasPrefix("ENTITY_ERROR.RELATIONSHIP") }) { return relationshipRecovery }
        if !codes.isEmpty, codes.allSatisfy({ $0.hasPrefix("ENTITY_ERROR.ATTRIBUTE") }) { return attributeRecovery }
        return conflictRecovery
    }

    static let conflictRecovery =
        "App Store Connect reported a conflict with current state (HTTP 409); this request wrote nothing. Reconcile to read that state, resolve the conflicting object or obtain a fresh grant, then resume."

    static let relationshipRecovery =
        "App Store Connect refused an object this write names (HTTP 409 ENTITY_ERROR.RELATIONSHIP); this request wrote nothing. Read that object: it may not exist yet, may not be usable in its current state, or the key may not see it. Repair that, then resume; if the plan names the wrong object, prepare a new plan."

    static let attributeRecovery =
        "App Store Connect refused values this write sends (HTTP 409 ENTITY_ERROR.ATTRIBUTE); this request wrote nothing. Reconcile first: if the codes say the object already exists, read it. Otherwise the plan's sealed values are refused and resume sends them unchanged, so prepare a new plan with corrected values."

    static let credentialRecovery =
        "App Store Connect refused the API key (HTTP 401/403). Fix the key, its issuer or its role in Users and Access, then resume with a current exact grant."
}
