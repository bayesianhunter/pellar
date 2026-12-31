import Foundation
import PellarASC
import PellarCore
@testable import PellarExecution
import Testing

func configurationReadResponse(_ data: JSONValue) throws -> ASCResponse {
    var document: [String: JSONValue] = ["data": data]
    if case .array(let rows) = data { document["meta"] = ["paging": ["total": .int(rows.count)]] }
    return .init(statusCode: 200, body: try CanonicalJSON.data(for: document))
}

func keyAuthorizedMatches(_ input: APIOperationInput, reader: ProtectedAPIReader, createdID: String?) async throws -> Bool {
    let change = try #require(input.keyAuthorizedChange)
    return try await OfficialMutationObservation.matches(change, input: input, reader: reader, catalog: .bundled(), createdID: createdID)
}

func applyProductConfiguration(_ input: APIOperationInput, transport: any ASCTransporting) async throws -> [String: JSONValue] {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: root) }
    let identity = APICredentialIdentity.individual(keyID: "SYNTHKEY01")
    let now = Date(), formatter = ISO8601DateFormatter()
    let catalog = try OfficialAPICatalog.bundled(), builder = try catalog.requestBuilder()
    let plan = try APIMutationPlan.create(input: input, account: identity, at: now, builder: builder)
    try OfficialAPIMutationPolicy.requireJournalStart(plan: plan, catalog: catalog)
    let store = APIMutationJournalStore(url: root.appendingPathComponent("journal.jsonl"), builder: builder)
    let journal = try store.start(plan: plan, at: now)
    let grant = APIMutationAuthorization(planHash: plan.planHash, runID: journal.runID, authorizationID: "product-consent",
        confirmationText: "Apply the previewed terms to the synthetic product", authorizedAt: formatter.string(from: now),
        expiresAt: formatter.string(from: now.addingTimeInterval(600)))
    let executor = OfficialAPIMutationExecution(transport: transport, identity: identity, catalog: catalog)
    let result = try await executor.apply(plan: plan, authorization: grant, store: store)
    #expect(result.journal.status == "http_succeeded" && !result.journal.businessReadbackVerified)
    let receipt = try store.load(plan: plan)
    if input.operationID.hasSuffix("CustomCodes_createInstance") || input.operationID.hasSuffix("OneTimeUseCodes_createInstance") {
        let other = try store.recordObservation(plan: plan, journal: receipt,
            facts: ["state": "matched", "resourceID": "unrelated"], at: Date())
        #expect(!other.businessReadbackVerified)
    }
    let facts = try await OfficialMutationObservation.read(plan: plan, identity: identity, transport: transport, catalog: catalog,
        createdID: receipt.createdResourceID)
    let observed = try store.recordObservation(plan: plan, journal: result.journal, facts: facts, at: Date())
    #expect(observed.businessReadbackVerified == (facts["state"] == "matched"))
    return facts
}
