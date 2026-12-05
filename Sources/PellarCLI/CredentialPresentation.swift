import Foundation
import PellarASC
import PellarCore

enum CredentialPresentation {
    static var storage: JSONValue {
        .object([
            "configurationContents": "identifiers_paths_and_routes_only",
            "runtimeKeyDirectory": .string("~/" + KeySetup.keyHome),
            "runtimeKeyName": "AuthKey_<KEYID>.p8 (team), ApiKey_<KEYID>.p8 (individual)",
            "directoryMode": "0700", "fileMode": "0600",
            "archivePolicy": "owner_managed_separate_backup",
            "importPolicy": "explicit_move_or_external_reference_no_overwrite",
        ])
    }

    static func metadata(_ identity: ASCLocalProfile?) -> [String: JSONValue] {
        let home = ASCOverrides.effectiveEnvironment["HOME"] ?? ""
        let parent = identity.map { ($0.privateKeyPath as NSString).deletingLastPathComponent }
        let location: String
        if parent == nil { location = "unavailable" }
        else if !home.isEmpty, parent == home + "/.appstoreconnect/private_keys" { location = "standard_runtime" }
        else if !home.isEmpty, parent == home + "/.appstoreconnect" { location = "legacy_asc" }
        else { location = "external_reference" }
        var metadata: [String: JSONValue] = ["keyKind": identity.map { .string($0.identity.kind.rawValue) } ?? .null,
            "privateKeyPath": identity.map { .string($0.privateKeyPath) } ?? .null,
            "storageKind": .string(location), "roleStatus": "unverified",
            "permissionStatus": "not_probed", "configuredUsesArePermissions": false]
        if case .team(let issuer, _)? = identity?.identity { metadata["issuerID"] = .string(issuer) }
        return metadata
    }

    static func analyticsPermissions(readStatus: String) -> JSONValue {
        .object([
            "reportRequestRead": .object(["operationID": "apps_analyticsReportRequests_getToManyRelated", "status": .string(readStatus)]),
            "reportRequestCreation": .object(["operationID": "analyticsReportRequests_createInstance",
                "requiredRole": "Admin", "status": "unverified",
                "nextAction": "select_explicit_creation_profile_and_authorize_exact_plan"]),
            "roleStatus": "unverified", "writeProbePerformed": false,
        ])
    }
    static let analyticsBoundary = "Read access does not verify Admin role or report-request creation. Creation needs its own configured operation route, exact plan and authorization; no write probe is performed."
}
