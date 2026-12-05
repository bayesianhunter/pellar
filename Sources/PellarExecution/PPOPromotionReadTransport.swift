import Foundation
import PellarASC
import PellarCore

/// Preserves server ordering while proving same-collection pagination and totals.
actor PPOPromotionReadTransport: ASCTransporting {
    private let base: any ASCTransporting
    private struct Traversal {
        var ids = Set<String>()
        var total: Int?
        var next: String?
        var cursors = Set<String>()
    }
    private var collections: [String: Traversal] = [:]
    init(base: any ASCTransporting) { self.base = base }

    func send(_ request: ASCRequest) async throws -> ASCResponse {
        guard request.method == "GET" else { throw invalid() }
        let response = try await base.send(request)
        guard (200...299).contains(response.statusCode) else { return response }
        let rawDocument = try JSONDecoder().decode(JSONValue.self, from: response.body)
        guard case .object(let document) = rawDocument else { throw invalid() }
        guard case .array(let rows)? = document["data"] else { return response }
        var query = request.query; query.removeValue(forKey: "cursor"); query.removeValue(forKey: "limit")
        let key = request.path + ":" + (try CanonicalJSON.sha256(of: query))
        var traversal = Traversal()
        if let cursor = request.query["cursor"] {
            guard let prior = collections[key], prior.next == cursor else { throw invalid() }
            traversal = prior
        }
        if case .int(let total)? = try? APIJSONPointer.value(in: rawDocument, at: "/meta/paging/total") {
            guard total >= 0, total <= 1000, traversal.total == nil || traversal.total == total else { throw invalid() }
            traversal.total = total
        }
        for row in rows {
            guard case .object(let member) = row, case .string(let id)? = member["id"], PhasedReleasePolicyContext.validResourceID(id),
                  traversal.ids.insert(id).inserted else { throw invalid() }
        }
        guard traversal.ids.count <= 1000 else { throw invalid() }
        if let next = try? APIJSONPointer.value(in: rawDocument, at: "/links/next"), next != JSONValue.null {
            guard case .string(let raw) = next, let url = URLComponents(string: raw), url.scheme == "https",
                  url.host == "api.appstoreconnect.apple.com", url.port == nil, url.user == nil, url.password == nil,
                  url.fragment == nil, url.percentEncodedPath == request.path,
                  url.queryItems?.filter({ $0.name == "cursor" }).count == 1,
                  let cursor = url.queryItems?.first(where: { $0.name == "cursor" })?.value,
                  !cursor.isEmpty, cursor.utf8.count <= 4096, traversal.cursors.insert(cursor).inserted else { throw invalid() }
            traversal.next = cursor
        } else {
            guard traversal.total == nil || traversal.total == traversal.ids.count else { throw invalid() }
            traversal.next = nil
        }
        collections[key] = traversal
        return response
    }
    private func invalid() -> OpsError {
        .init(code: .remoteStateError, message: "PPO promotion collection completeness, ordering or pagination cannot be proven; no write was dispatched.")
    }
}
