import Foundation
import PellarASC
import PellarCore

/// Permission evidence never participates in identity selection. Each observed
/// result replaces only the record for the same app, operation and public key.
struct OperationAccess: Codable {
    let app: String
    let operation: String
    let identity: APICredentialIdentity
    let observedAt: Date
    let status: Int

    private static func directory(app: String) throws -> URL {
        let config = URL(fileURLWithPath: try LocalConfiguration.path())
        return config.deletingLastPathComponent().appendingPathComponent(".pellar-access")
            .appendingPathComponent(try CanonicalJSON.sha256(of: [config.path, app]))
    }

    private var recordKey: String {
        get throws { try CanonicalJSON.sha256(of: JSONValue.object(["operation": .string(operation), "identity": identity.json])) }
    }

    func record() throws {
        let path = try Self.directory(app: app).appendingPathComponent(recordKey + ".json").path
        try SecureLocalFile.writePrivate(JSONEncoder().encode(self), to: path)
    }

    // Only old operation hints used an untagged team identity. Never relax
    // decoding for credentials, authorizations or sealed plans.
    private static func decodeHint(_ bytes: Data) throws -> Self {
        let decoder = JSONDecoder()
        do { return try decoder.decode(Self.self, from: bytes) }
        catch {
            guard case .object(var record) = try CanonicalJSON.value(from: bytes),
                  case .object(var fields)? = record["identity"],
                  Set(fields.keys) == ["issuerID", "keyID"] else { throw error }
            fields["kind"] = "team"
            record["identity"] = .object(fields)
            return try decoder.decode(Self.self, from: CanonicalJSON.data(for: JSONValue.object(record)))
        }
    }

    static func denials(app: String) throws -> [Self] {
        let root = try directory(app: app)
        guard FileManager.default.fileExists(atPath: root.path) else { return [] }
        var latest: [String: Self] = [:]
        for file in try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            where file.pathExtension == "json" {
            let bytes = try SecureLocalFile.readBoundedRegularFile(at: file.path, maximumBytes: 8192,
                requiresPrivateOwnership: true, subject: "ASC operation access")
            let item = try decodeHint(bytes)
            guard item.app == app, item.status == 403 || (200...299).contains(item.status) else { continue }
            // Old and current filenames can coexist for the same signer.
            let key = try item.recordKey
            if let old = latest[key], old.observedAt > item.observedAt ||
                (old.observedAt == item.observedAt && old.status == 403) { continue }
            latest[key] = item
        }
        return latest.values.filter { $0.status == 403 }
    }

    /// Without an app and a positively identified signer, no operation can be ruled out.
    static func deniedOperations(app: String?, project: String?, credentials: ASCCredentialOptions) throws -> Set<String> {
        guard let app else { return [] }
        let records = try denials(app: app)
        var denied = Set<String>()
        for record in records {
            let flags = try credentials.flags(project: project, capability: KeyCapability(rawValue: record.operation))
            if (try? ASCCredentialsResolver.identity(flags: flags)) == record.identity {
                denied.insert(record.operation)
            }
        }
        return denied
    }

    static func appID(input: APIOperationInput, operation: OfficialAPICatalog.Operation,
                      policy: APIMutationPolicyContext? = nil) -> String? {
        switch policy {
        case .protectedOperation(let context): return context.appID
        case .phasedRelease(let context): return context.appID
        case .ppoPromotion(let context): return context.appID
        case nil: break
        }
        if operation.path.hasPrefix("/v1/apps/{id}"), case .string(let app)? = input.path["id"] { return app }
        guard case .object(let root)? = input.body, case .object(let resource)? = root["data"],
              case .object(let relationships)? = resource["relationships"], case .object(let relation)? = relationships["app"],
              case .object(let app)? = relation["data"], app["type"] == .string("apps"), case .string(let id)? = app["id"] else { return nil }
        return id
    }
}

struct OperationAccessTransport: ASCTransporting {
    let base: any ASCTransporting
    let operation: String
    let method: String
    let path: String
    let app: String?
    let identity: APICredentialIdentity

    func validate(_ request: ASCRequest) throws { try base.validate(request) }

    func send(_ request: ASCRequest) async throws -> ASCResponse {
        let response = try await base.send(request)
        if request.method == method, request.path == path, let app,
           (200...299).contains(response.statusCode) || Self.permissionDenied(response) {
            // Failure to persist a discovery hint must never obscure an ASC write result.
            try? OperationAccess(app: app, operation: operation, identity: identity,
                observedAt: Date(), status: response.statusCode).record()
        }
        return response
    }

    private static func permissionDenied(_ response: ASCResponse) -> Bool {
        guard response.statusCode == 403, let root = try? JSONSerialization.jsonObject(with: response.body) as? [String: Any],
              let errors = root["errors"] as? [[String: Any]], !errors.isEmpty else { return false }
        return errors.allSatisfy { ($0["code"] as? String) == "FORBIDDEN_ERROR" }
    }
}
