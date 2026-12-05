import Foundation
import PellarASC
import PellarCore
import Testing
@testable import PellarExecution

actor ReviewScreenshotWire: ASCTransporting {
    let inputName: String
    let size: Int
    let md5: String
    let lost: String?
    private var reserved = false
    private var committed = false
    private var requests: [ASCRequest] = []
    init(name: String, size: Int, md5: String, lost: String?) { inputName = name; self.size = size; self.md5 = md5; self.lost = lost }
    func send(_ request: ASCRequest) async throws -> ASCResponse {
        requests.append(request)
        let path = request.path
        let parent: JSONValue = ["type": "inAppPurchases", "id": "product", "attributes": ["name": "Product", "inAppPurchaseType": "CONSUMABLE"]]
        let screenshot: JSONValue = ["type": "inAppPurchaseAppStoreReviewScreenshots", "id": "reservation", "attributes": [
            "fileName": .string(inputName), "fileSize": .int(size), "sourceFileChecksum": .string(md5),
            "assetDeliveryState": ["state": committed ? "COMPLETE" : "AWAITING_UPLOAD"],
            "uploadOperations": [["method": "PUT", "url": "https://upload.synthetic.example/resource?opaque=signed", "offset": 0, "length": .int(size), "requestHeaders": []]]],
            "relationships": ["inAppPurchaseV2": ["data": ["type": "inAppPurchases", "id": "product"]]]]
        let result: JSONValue
        switch path {
        case "/v1/apps/101": result = ["type": "apps", "id": "101", "attributes": ["bundleId": "com.example.app"]]
        case "/v1/apps/101/inAppPurchasesV2": result = .array([parent])
        case "/v1/apps/101/subscriptionGroups": result = []
        case "/v2/inAppPurchases/product/appStoreReviewScreenshot":
            if !reserved { return .init(statusCode: 404) }
            result = screenshot
        case "/v1/inAppPurchaseAppStoreReviewScreenshots" where request.method == "POST":
            reserved = true
            if lost == "reserve" { throw OpsError(code: .transportError, message: "Lost reservation response") }
            result = screenshot
        case "/v1/inAppPurchaseAppStoreReviewScreenshots/reservation" where request.method == "PATCH":
            committed = true
            if lost == "commit" { throw OpsError(code: .transportError, message: "Lost commit response") }
            result = ["type": "inAppPurchaseAppStoreReviewScreenshots", "id": "reservation"]
        case "/v1/inAppPurchaseAppStoreReviewScreenshots/reservation": result = screenshot
        default: throw OpsError(code: .internalError, message: "Unexpected screenshot fixture path \(path)")
        }
        return .init(statusCode: request.method == "POST" ? 201 : 200, body: try CanonicalJSON.data(for: ["data": result]))
    }
    func writes() -> [ASCRequest] { requests.filter { $0.method != "GET" } }
}

actor ReviewScreenshotBinary: BuildUploadBinaryTransporting {
    private var parts: [Data] = []
    let fail: Bool
    init(fail: Bool = false) { self.fail = fail }
    func upload(operation: ASCUploadOperation, bytes: Data) async throws -> BuildUploadBinaryResponse {
        #expect(operation.method == "PUT")
        #expect(operation.requestHeaders?.allSatisfy { $0.name?.lowercased() != "authorization" } ?? true)
        parts.append(bytes)
        if fail { throw OpsError(code: .transportError, message: "Unknown transfer outcome") }
        return .init(statusCode: 200, entityTag: "synthetic")
    }
    func count() -> Int { parts.count }
}

@Suite("Product review screenshot upload")
struct ProductReviewScreenshotTests {
    let identity: APICredentialIdentity = .individual(keyID: "synthetic")
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    func input() throws -> (URL, Data) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("review-\(UUID()).png")
        let data = Data([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 1, 2, 3, 4])
        try data.write(to: url)
        return (url, data)
    }
    @Test("one exact upload grant covers reservation, binary transfer and commit with durable stage evidence")
    func success() async throws { try await exercise(lost: nil) }
    @Test("lost reservation, transfer or commit is never replayed", arguments: ["reserve", "transfer", "commit"])
    func interrupted(lost: String) async throws { try await exercise(lost: lost) }
    func exercise(lost: String?) async throws {
        let (url, bytes) = try input(); defer { try? FileManager.default.removeItem(at: url) }
        let wire = ReviewScreenshotWire(name: url.lastPathComponent, size: bytes.count, md5: ProductReviewScreenshotWorkflow.checksum(bytes), lost: lost)
        let client = ASCClient(transport: wire)
        let plan = try await ProductReviewScreenshotWorkflow.prepare(client: client, appID: "101", kind: .inAppPurchase,
            parentID: "product", path: url.path, identity: identity, at: now)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("review-upload-\(UUID())")
        try AssetLibraryFiles.prepareDirectory(root); defer { try? FileManager.default.removeItem(at: root) }
        let store = ProductPageJournalStore(url: root.appendingPathComponent("journal.jsonl"))
        let initial = try store.start(plan: plan, at: now)
        let grant = ProductPageAuthorization(planHash: plan.planHash, runID: initial.runID, entries: [.init(authorizationID: "upload-grant", action: .uploadProductReviewScreenshot,
            confirmationText: "Upload this exact parent review screenshot only", authorizedAt: ISO8601DateFormatter().string(from: now.addingTimeInterval(-1)),
            expiresAt: ISO8601DateFormatter().string(from: now.addingTimeInterval(1000)), scopeSHA256: try ProductPageAuthorization.scope(plan: plan, action: .uploadProductReviewScreenshot))])
        let binary = ReviewScreenshotBinary(fail: lost == "transfer")
        let engine = ProductPageExecution(client: client, now: { now }, sleep: {}, identity: identity, binaryTransport: binary)
        if lost == nil {
            let result = try await engine.execute(plan: plan, store: store, authorization: grant, observeOnly: false)
            #expect(result.finished)
            #expect(result.events.filter { $0.kind == .intent }.count == 1)
            #expect(result.events.contains { $0.evidence["stage"] == .string("dispatching_range") })
            #expect(await binary.count() == 1)
        } else {
            await #expect(throws: OpsError.self) { _ = try await engine.execute(plan: plan, store: store, authorization: grant, observeOnly: false) }
            let writes = await wire.writes().count, transfers = await binary.count()
            let result = try await engine.execute(plan: plan, store: store, authorization: grant, observeOnly: true)
            #expect(await wire.writes().count == writes)
            #expect(await binary.count() == transfers)
            #expect(lost == "commit" ? result.finished : !result.finished)
        }
        let journal = try store.load(plan: plan)
        let contents = String(decoding: try Data(contentsOf: store.url), as: UTF8.self)
        #expect(!contents.contains("upload.synthetic.example") && !contents.contains("opaque=signed"))
        #expect(await wire.writes().filter { $0.method == "POST" }.count == 1)
        #expect(journal.events.allSatisfy { $0.evidence["approval_verified"] != .bool(true) })
    }
    @Test("file drift refuses upload before reservation")
    func fileDrift() async throws {
        let (url, bytes) = try input(); defer { try? FileManager.default.removeItem(at: url) }
        let wire = ReviewScreenshotWire(name: url.lastPathComponent, size: bytes.count, md5: ProductReviewScreenshotWorkflow.checksum(bytes), lost: nil)
        let client = ASCClient(transport: wire)
        let plan = try await ProductReviewScreenshotWorkflow.prepare(client: client, appID: "101", kind: .inAppPurchase, parentID: "product", path: url.path, identity: identity, at: now)
        try Data([1, 2]).write(to: url)
        await #expect(throws: OpsError.self) {
            try await ProductReviewScreenshotWorkflow.validate(client: client, input: plan.draft.operations[0].reviewScreenshot!, identity: identity)
        }
        #expect(await wire.writes().isEmpty)
    }
}
