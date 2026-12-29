import Foundation
import PellarCore

/// Only identifiers belong in durable evidence; Apple's prose can reflect submitted secrets.
public enum ASCErrorDiagnostics {
    private enum Destination {
        case liveOutput
        case journalEvidence
    }

    private static let resources: Set<String> = [
        "appAssetLibraryPlacements", "appAssetLibraryPlacementOrderingRequests", "appAssetLibraryImages", "appAssetLibraryVideos",
        "apps", "appInfos", "appInfoLocalizations", "appStoreVersions",
        "appStoreVersionLocalizations", "appStoreReviewDetails", "builds", "betaTesters", "betaGroups",
        "appEncryptionDeclarations", "ageRatingDeclarations", "reviewSubmissions",
        "reviewSubmissionItems", "appScreenshotSets", "appScreenshots",
        "appPreviewSets", "appPreviews", "inAppPurchases", "subscriptions",
        "subscriptionGroups", "subscriptionGroupLocalizations", "subscriptionLocalizations",
    ]
    private static let fields: Set<String> = [
        "placementGroup", "placementType", "orderedPlacements", "appStoreVersionLocalization", "appCustomProductPageLocalization", "appStoreVersionExperimentTreatmentLocalization",
        "name", "subtitle", "description", "keywords", "promotionalText", "whatsNew",
        "supportUrl", "marketingUrl", "privacyPolicyUrl", "privacyPolicyText", "privacyChoicesUrl",
        "demoAccountName", "demoAccountPassword", "demoAccountRequired", "contactFirstName",
        "contactLastName", "contactEmail", "contactPhone", "notes", "copyright", "locale",
        "usesNonExemptEncryption", "releaseType", "earliestReleaseDate", "reviewType",
        "app", "build", "appStoreVersion", "reviewSubmission", "screenshotDisplayType", "email", "betaGroups", "betaTesters",
    ]

    private static func diagnostic(
        code: String?, status: String?, resource: String?, pointer: String?, destination: Destination
    ) -> [String: JSONValue] {
        var result: [String: JSONValue] = [:]
        if let code, !code.isEmpty, code.utf8.count <= 128,
           code.utf8.allSatisfy({ (65...90).contains($0) || (48...57).contains($0) || $0 == 95 || $0 == 46 }) {
            result["code"] = .string(code)
        }
        if let status, status.count == 3, let value = Int(status), (100...599).contains(value) {
            result["status"] = .string(String(value))
        }
        if let resource, resources.contains(resource) { result["resource"] = .string(resource) }
        if let pointer, let field = fieldName(in: pointer),
           destination == .liveOutput || fields.contains(field) || AgeRatingAssessment.attributeFields.contains(field) {
            result["pointer"] = .string(pointer)
        }
        return result
    }

    private static func fieldName(in pointer: String) -> String? {
        if pointer.range(of: #"\A/data/[0-9]{1,2}/(id|type)\z"#, options: .regularExpression) != nil {
            return String(pointer.split(separator: "/")[2])
        }
        if pointer.range(of: #"\A/data/relationships/(betaGroups|betaTesters)/data(?:/[0-9]{1,2}(?:/(?:id|type))?)?\z"#,
                         options: .regularExpression) != nil {
            return String(pointer.split(separator: "/")[2])
        }
        let parts = pointer.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 4, parts[0].isEmpty, parts[1] == "data",
              ["attributes", "relationships"].contains(parts[2]) else { return nil }
        let field = String(parts[3])
        guard field.range(of: #"\A[A-Za-z_][A-Za-z0-9_]{0,127}\z"#, options: .regularExpression) != nil else {
            return nil
        }
        return field
    }

    static func decode(_ body: Data) -> [JSONValue] {
        guard let root = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let errors = root["errors"] as? [Any] else { return [] }
        var result: [JSONValue] = []
        func visit(_ errors: [Any], resource: String?, depth: Int) {
            guard depth < 6 else { return }
            for case let error as [String: Any] in errors.prefix(32) {
                guard result.count < 32 else { return }
                let source = error["source"] as? [String: Any]
                let row = diagnostic(code: error["code"] as? String, status: error["status"] as? String,
                                     resource: resource, pointer: source?["pointer"] as? String, destination: .liveOutput)
                if !row.isEmpty { result.append(.object(row)) }
                guard let meta = error["meta"] as? [String: Any],
                      let associated = meta["associatedErrors"] as? [String: Any] else { continue }
                for key in associated.keys.sorted().prefix(32) {
                    guard let children = associated[key] as? [Any] else { continue }
                    let parts = key.split(separator: "/")
                    let kind = parts.first == "v1" || parts.first == "v2" ? parts.dropFirst().first : parts.first
                    visit(children, resource: kind.map(String.init), depth: depth + 1)
                }
            }
        }
        visit(errors, resource: nil, depth: 0)
        return result
    }

    public static func evidence(for error: OpsError) -> [String: JSONValue] {
        sanitizedDetails(for: error, destination: .journalEvidence)
    }

    public static func liveOutput(for error: OpsError) -> [String: JSONValue] {
        sanitizedDetails(for: error, destination: .liveOutput)
    }

    private static func sanitizedDetails(for error: OpsError, destination: Destination) -> [String: JSONValue] {
        var result: [String: JSONValue] = [:]
        if case .int(let status)? = error.details?["httpStatus"], (100...599).contains(status) {
            result["httpStatus"] = .int(status)
        }
        if case .array(let rows)? = error.details?["ascDiagnostics"] {
            let safe = rows.prefix(32).compactMap { value -> JSONValue? in
                guard case .object(let row) = value else { return nil }
                func string(_ key: String) -> String? {
                    guard case .string(let value)? = row[key] else { return nil }
                    return value
                }
                let item = diagnostic(code: string("code"), status: string("status"),
                                      resource: string("resource"), pointer: string("pointer"), destination: destination)
                return item.isEmpty ? nil : .object(item)
            }
            if !safe.isEmpty { result["ascDiagnostics"] = .array(safe) }
        }
        return result
    }

    public static func message(for error: OpsError) -> String {
        if case .int(let status)? = error.details?["httpStatus"], (100...599).contains(status) {
            return "\(error.code.rawValue) (HTTP \(status))."
        }
        if error.details?["ascDiagnostics"] != nil {
            return error.code.rawValue
        }
        return error.message
    }
}
