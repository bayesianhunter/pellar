import Foundation

public enum AppleUpstream {
    public static let helpURL = "https://developer.apple.com/help/app-store-connect/reference/app-information/required-localizable-and-editable-properties"
    public static let releasesURL = "https://developer.apple.com/news/releases/rss/releases.rss"

    static func operations(_ document: [String: Any]) throws -> [String: [String: Any]] {
        guard let paths = document["paths"] as? [String: [String: Any]], !paths.isEmpty,
              let version = (document["info"] as? [String: Any])?["version"] as? String, !version.isEmpty else {
            throw DevelopmentError("Invalid candidate OpenAPI document")
        }
        var result: [String: [String: Any]] = [:]
        for (path, item) in paths {
            for method in CatalogGenerator.methods {
                guard let operation = item[method] as? [String: Any] else { continue }
                guard let id = operation["operationId"] as? String, !id.isEmpty, result[id] == nil else {
                    throw DevelopmentError("Missing or duplicate candidate operation ID")
                }
                result[id] = ["path": path, "method": method, "definition": operation,
                    "parameters": item["parameters"] ?? [], "servers": document["servers"] ?? []]
            }
        }
        try DevelopmentIO.require(!result.isEmpty, "Candidate has no operations")
        return result
    }

    static let fingerprintsPath = "Vendor/apple-openapi-fingerprints.json"

    /// `OfficialAPIFingerprints` in Core recomputes these hashes at runtime; any change to the record shape or
    /// rendering must change both, or every newer Apple specification is refused.
    static func fingerprints(_ document: [String: Any], hash: String) throws -> [String: Any] {
        let operations = try operations(document)
        let schemas = (document["components"] as? [String: Any])?["schemas"] as? [String: Any] ?? [:]
        let operationHashes = try operations.mapValues { try DevelopmentIO.hash(DevelopmentIO.json($0)) }
        let schemaHashes = try schemas.mapValues { try DevelopmentIO.hash(DevelopmentIO.json(["value": $0])) }
        return ["specSHA256": hash, "operations": operationHashes, "schemas": schemaHashes,
                "openapi": document["openapi"] as? String ?? "", "document": try DevelopmentIO.hash(DevelopmentIO.json(envelope(document)))]
    }

    /// Everything the operation and schema fingerprints do not cover, except `info`: path-item keys besides
    /// identified operations, other components, security and top-level fields.
    static func envelope(_ document: [String: Any]) -> [String: Any] {
        var result = document
        result.removeValue(forKey: "info")
        if let paths = document["paths"] as? [String: Any] {
            result["paths"] = paths.mapValues { value -> Any in
                guard let item = value as? [String: Any] else { return value }
                return item.filter { key, value in !(CatalogGenerator.methods.contains(key) && (value as? [String: Any])?["operationId"] is String) }
            }
        }
        if var components = document["components"] as? [String: Any] {
            components.removeValue(forKey: "schemas")
            result["components"] = components
        }
        return result
    }

    static func changes(_ old: [String: Any], _ new: [String: Any]) throws -> [String: Any] {
        try fingerprintChanges(fingerprints(old, hash: ""), fingerprints(new, hash: ""))
    }

    private static func fingerprintChanges(_ old: [String: Any], _ new: [String: Any]) throws -> [String: Any] {
        guard let before = old["operations"] as? [String: String], let after = new["operations"] as? [String: String],
              let oldSchemas = old["schemas"] as? [String: String], let newSchemas = new["schemas"] as? [String: String] else {
            throw DevelopmentError("Invalid OpenAPI comparison baseline")
        }
        return ["added": Set(after.keys).subtracting(before.keys).sorted(),
            "removed": Set(before.keys).subtracting(after.keys).sorted(),
            "changed": Set(before.keys).intersection(after.keys).filter { before[$0] != after[$0] }.sorted(),
            "changedSchemas": Set(oldSchemas.keys).union(newSchemas.keys).filter { oldSchemas[$0] != newSchemas[$0] }.sorted(),
            "operationCount": after.count]
    }

    static func helpHash(_ raw: Data) throws -> String {
        guard let text = String(data: raw, encoding: .utf8),
              let main = try DevelopmentIO.matches(#"(?is)<main\b[^>]*>(.*?)</main>"#, text).first,
              main.contains("<table") else { throw DevelopmentError("Official help content is missing its settings tables") }
        return DevelopmentIO.hash(Data(main.utf8))
    }

    static func releaseEntry(_ raw: Data) throws -> String {
        guard let text = String(data: raw, encoding: .utf8) else { throw DevelopmentError("Invalid release feed encoding") }
        for item in try DevelopmentIO.matches(#"(?is)<item\b[^>]*>(.*?)</item>"#, text) {
            if let title = try DevelopmentIO.matches(#"(?is)<title>(.*?)</title>"#, item).first,
               title.contains("App Store Connect API") {
                guard let link = try DevelopmentIO.matches(#"(?is)<link>(.*?)</link>"#, item).first,
                      link.hasPrefix("https://developer.apple.com/") else { throw DevelopmentError("Invalid official release entry") }
                return title + "\n" + link
            }
        }
        throw DevelopmentError("Release feed has no App Store Connect API entry; source review required")
    }

    public static func run(root: URL, output: URL, spec: URL? = nil, help: URL? = nil,
                           releases: URL? = nil, prepare: Bool = false) throws {
        try DistributionBuilder.requireExternalNew(output, root: root)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        func input(_ local: URL?, _ url: String, _ name: String) throws -> Data {
            if let local { return try DevelopmentIO.read(local, maximum: SpecificationInput.maximumInputBytes) }
            let path = output.appendingPathComponent(name)
            _ = try DevelopmentIO.command("/usr/bin/curl", ["--fail", "--location", "--proto", "=https", "--proto-redir", "=https", "--connect-timeout", "15", "--max-time", "90", "--max-filesize", "33554432", url, "--output", path.path])
            return try DevelopmentIO.read(path, maximum: SpecificationInput.maximumInputBytes)
        }
        let raw = try SpecificationInput.extract(input(spec, DevelopmentIO.specificationURL, "openapi.zip"))
        let candidate = try DevelopmentIO.object(raw)
        let fingerprintPath = root.appendingPathComponent(Self.fingerprintsPath)
        let old = try DevelopmentIO.object(DevelopmentIO.read(fingerprintPath))
        let helpRaw = try input(help, helpURL, "help.html"), releasesRaw = try input(releases, releasesURL, "releases.rss")
        let hash = DevelopmentIO.hash(raw), helpDigest = try helpHash(helpRaw), release = try releaseEntry(releasesRaw)
        let lock = try DevelopmentIO.object(DevelopmentIO.read(root.appendingPathComponent("Vendor/apple-openapi-lock.json")))
        let helpLock = try DevelopmentIO.object(DevelopmentIO.read(root.appendingPathComponent("Vendor/apple-settings-help.json")))
        let baselinePath = root.appendingPathComponent("Vendor/apple-upstream-baseline.json")
        let baseline = FileManager.default.fileExists(atPath: baselinePath.path) ? try DevelopmentIO.object(DevelopmentIO.read(baselinePath)) : [:]
        try DevelopmentIO.require(old["specSHA256"] as? String == lock["specSHA256"] as? String, "OpenAPI baseline and lock disagree")
        let next = try fingerprints(candidate, hash: hash)
        let diff = try fingerprintChanges(old, next)
        let specChanged = hash != lock["specSHA256"] as? String
        let helpChanged = helpDigest != helpLock["contentSHA256"] as? String
        let releaseChanged = release != baseline["releaseEntry"] as? String
        let fingerprint = DevelopmentIO.hash(Data((hash + helpDigest + release).utf8))
        let coverage = try DevelopmentIO.object(DevelopmentIO.read(root.appendingPathComponent("Sources/PellarCore/Resources/OfficialAPI/coverage.json")))
        let impacted = Set((diff["changed"] as? [String] ?? []) + (diff["removed"] as? [String] ?? []))
        let workflows = Set(CatalogGenerator.rows(coverage["operations"]).filter { impacted.contains($0["operationID"] as? String ?? "") }.flatMap { CatalogGenerator.strings($0["workflowIDs"]) }).sorted()
        let report: [String: Any] = ["schemaVersion": "pellar/1.0.0", "changed": specChanged || helpChanged || releaseChanged,
            "candidateVersion": (candidate["info"] as? [String: Any])?["version"] ?? "", "specificationSHA256": hash,
            "specChanged": specChanged, "helpChanged": helpChanged, "releaseChanged": releaseChanged,
            "releaseEntry": release, "fingerprint": fingerprint, "diff": diff, "affectedWorkflows": workflows,
            "schemaImpactRequiresReview": !(diff["changedSchemas"] as? [String] ?? []).isEmpty,
            "provenance": spec == nil && help == nil && releases == nil ? "official_https_downloads" : "local_inputs_unverified",
            "liveASCVerified": false]
        try DevelopmentIO.write(raw, output.appendingPathComponent("openapi.json"))
        try DevelopmentIO.write(helpRaw, output.appendingPathComponent("help.html"))
        try DevelopmentIO.write(releasesRaw, output.appendingPathComponent("releases.rss"))
        try DevelopmentIO.write(DevelopmentIO.json(report), output.appendingPathComponent("report.json"))
        if prepare, report["changed"] as? Bool == true {
            if specChanged {
                let newLock: [String: Any] = ["schemaVersion": "pellar/1.0.0", "specVersion": report["candidateVersion"]!, "specSHA256": hash, "sourceURL": DevelopmentIO.specificationURL]
                try DevelopmentIO.write(DevelopmentIO.json(newLock), root.appendingPathComponent("Vendor/apple-openapi-lock.json"))
                try DevelopmentIO.write(DevelopmentIO.json(next), fingerprintPath)
                // Synthetic evidence is bound to exact specification bytes and must be re-earned.
                try DevelopmentIO.write(DevelopmentIO.json(["schemaVersion": "1.0.0", "records": []]), root.appendingPathComponent("Vendor/pellar-api-universal-verification-policy.json"))
            }
            try DevelopmentIO.write(DevelopmentIO.json(report), root.appendingPathComponent("Vendor/apple-upstream-review.json"))
        }
    }
}
