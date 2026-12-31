import Foundation

public enum APIMutationFiles {
    public static func readPlan(at url: URL, builder: OpenAPIRequestBuilder, localRecordOnly: Bool = false) throws -> APIMutationPlan {
        let bytes = try read(url, maximumBytes: APIMutationPlan.maximumArtifactBytes), object = try object(bytes)
        try keys(object, ["draft", "planHash"])
        guard let draft = object["draft"] as? [String: Any], let account = draft["account"] as? [String: Any] else { throw invalid() }
        try keys(draft, ["schemaVersion", "createdAt", "account", "routingProject", "input", "runtimeBindings", "templateRequestSHA256", "specificationSHA256", "compatibilityProfile", "policyContext", "readback"])
        if let raw = draft["readback"] {
            guard let readback = raw as? [String: Any] else { throw invalid() }
            try keys(readback, ["kind", "path", "parentID", "leaderboardID", "resourceType", "method", "guidance"])
        }
        try keys(account, ["kind", "issuerID", "keyID"])
        if let bindings = draft["runtimeBindings"] as? [[String: Any]] { try bindingKeys(bindings) }
        if let rawContext = draft["policyContext"] {
            guard let context = rawContext as? [String: Any], let kind = context["kind"] as? String else { throw invalid() }
            if kind == "protected_operation" {
                try keys(context, ["kind", "protectedOperation"])
                guard let value = context["protectedOperation"] as? [String: Any] else { throw invalid() }
                try keys(value, ["schemaVersion", "projectID", "policySHA256", "appID", "bundleID", "action", "input", "parentID", "witnesses", "observedAt"])
                guard let input = value["input"] as? [String: Any] else { throw invalid() }
                try keys(input, ["operationID", "path", "query", "body", "accept"])
            } else if kind == "ppo_promotion" {
                try keys(context, ["kind", "ppoPromotion"])
                guard let value = context["ppoPromotion"] as? [String: Any] else { throw invalid() }
                try promotionKeys(value)
            } else {
            guard kind == "phased_release", let phased = context["phasedRelease"] as? [String: Any],
                  let baseline = phased["baseline"] as? [String: Any] else { throw invalid() }
            try keys(context, ["kind", "phasedRelease"])
            try keys(phased, ["schemaVersion", "projectID", "policySHA256", "appID", "bundleID", "versionID", "platform",
                "marketingVersion", "versionState", "buildID", "buildNumber", "priorReleasedVersionID", "priorReleasedVersionState", "action", "observedAt", "baseline"])
            try keys(baseline, ["phaseID", "state", "startDate", "currentDay", "totalPauseDuration"])
            }
        }
        let plan: APIMutationPlan = try decode(bytes)
        try plan.validate(builder: builder, localRecordOnly: localRecordOnly); return plan
    }
    public static func readAuthorization(at url: URL) throws -> APIMutationAuthorization {
        let bytes = try read(url)
        try keys(object(bytes), ["schemaVersion", "planHash", "runID", "authorizationID", "confirmationText", "authorizedAt", "expiresAt"])
        return try decode(bytes)
    }
    public static func readBindings(at url: URL) throws -> [APIRuntimeValueBinding] {
        let bytes = try read(url)
        guard let array = try JSONSerialization.jsonObject(with: bytes) as? [[String: Any]] else { throw invalid() }
        try bindingKeys(array); return try decode(bytes)
    }
    public static func writePlan(_ plan: APIMutationPlan, builder: OpenAPIRequestBuilder, to url: URL) throws {
        try plan.validate(builder: builder); try write(plan, to: url)
    }
    public static func writeAuthorization(_ grant: APIMutationAuthorization, plan: APIMutationPlan,
        runID: String, at: Date, to url: URL) throws {
        try grant.validate(plan: plan, runID: runID, at: at); try write(grant, to: url)
    }
    private static func read(_ url: URL, maximumBytes: Int = 4 * 1024 * 1024) throws -> Data {
        guard let bytes = try SecureLocalFile.readBoundedRegularFileIfPresent(at: url.path,
            maximumBytes: maximumBytes, requiresPrivateOwnership: true, subject: "API mutation artifact") else { throw invalid() }
        return bytes
    }
    private static func write<T: Encodable>(_ value: T, to url: URL) throws {
        try AssetLibraryFiles.prepareDirectory(url.deletingLastPathComponent())
        guard try SecureLocalFile.publishPrivate(CanonicalJSON.data(for: value), at: url.path, replacingExisting: false) else {
            throw OpsError(code: .configurationError, message: "Refusing to overwrite an API mutation artifact.")
        }
    }
    private static func promotionKeys(_ value: [String: Any]) throws {
        try keys(value, ["schemaVersion", "projectID", "policySHA256", "bundleID", "appID", "experiment", "treatmentID", "version", "mediaEffects", "observedAt"])
        guard let experiment = value["experiment"] as? [String: Any],
              let treatments = experiment["treatments"] as? [[String: Any]],
              let version = value["version"] as? [String: Any],
              let effects = value["mediaEffects"] as? [[String: Any]] else { throw invalid() }
        try keys(experiment, ["id", "appID", "platform", "state", "startDate", "endDate", "treatments"])
        for treatment in treatments { try keys(treatment, ["id", "experimentID", "promotedDate"]) }
        try keys(version, ["id", "appID", "platform", "state"])
        for effect in effects {
            try keys(effect, ["locale", "displayGroup", "kind", "baseline", "replacement"])
            guard let baseline = effect["baseline"] as? [[String: Any]],
                  let replacement = effect["replacement"] as? [[String: Any]] else { throw invalid() }
            for media in baseline + replacement { try keys(media, ["storage", "value", "previewFrameTimeCode"]) }
        }
    }
    private static func bindingKeys(_ array: [[String: Any]]) throws {
        for item in array { try keys(item, ["bodyPointer", "service", "account", "valuePointer"]) }
    }
    private static func keys(_ object: [String: Any], _ allowed: Set<String>) throws {
        guard Set(object.keys).isSubset(of: allowed) else { throw invalid() }
    }
    private static func object(_ bytes: Data) throws -> [String: Any] {
        guard let object = try JSONSerialization.jsonObject(with: bytes) as? [String: Any] else { throw invalid() }; return object
    }
    private static func decode<T: Decodable>(_ bytes: Data) throws -> T {
        do { return try JSONDecoder().decode(T.self, from: bytes) }
        catch { throw invalid() }
    }
    private static func invalid() -> OpsError { .init(code: .configurationError, message: "API mutation artifact is missing or contains invalid/unknown fields.") }
}
