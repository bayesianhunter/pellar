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

    func record() throws {
        let name = try CanonicalJSON.sha256(of: JSONValue.object(["operation": .string(operation), "identity": identity.json]))
        let path = try Self.directory(app: app).appendingPathComponent(name + ".json").path
        try SecureLocalFile.writePrivate(JSONEncoder().encode(self), to: path)
    }

    static func denials(app: String) throws -> [Self] {
        let root = try directory(app: app)
        guard FileManager.default.fileExists(atPath: root.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }.compactMap { file in
                let bytes = try SecureLocalFile.readBoundedRegularFile(at: file.path, maximumBytes: 8192,
                    requiresPrivateOwnership: true, subject: "ASC operation access")
                let item = try JSONDecoder().decode(Self.self, from: bytes)
                return item.app == app && item.status == 403 ? item : nil
            }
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
