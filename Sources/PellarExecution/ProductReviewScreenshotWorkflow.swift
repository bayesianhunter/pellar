import CryptoKit
import Foundation
import PellarASC
import PellarCore

public enum ProductReviewScreenshotWorkflow {
    public static func file(_ path: String) throws -> Data {
        let data = try SecureLocalFile.readBoundedRegularFile(at: path, maximumBytes: 50 * 1_024 * 1_024,
            requiresPrivateOwnership: false, subject: "Product review screenshot")
        guard data.starts(with: [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]) || data.starts(with: [0xff, 0xd8, 0xff]) else {
            throw ProductReviewSnapshot.blocked("Select a regular PNG or JPEG review screenshot.")
        }
        return data
    }
    public static func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    static func checksum(_ data: Data) -> String { Insecure.MD5.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    public static func prepare(client: ASCClient, appID: String, kind: ProductReviewKind, parentID: String, path: String,
                               identity: APICredentialIdentity, at: Date) async throws -> ProductPagePlan {
        let app = try await client.getApp(id: appID)
        guard app.id == appID, let bundle = app.attributes?.bundleId else { throw ProductReviewSnapshot.blocked("App identity is unverified.") }
        let data = try file(path)
        let input = ProductReviewScreenshot(appID: appID, bundleID: bundle, identity: identity, kind: kind, parentID: parentID,
            path: path, fileName: URL(fileURLWithPath: path).lastPathComponent, fileSize: Int64(data.count), sha256: digest(data), md5: checksum(data))
        try await validate(client: client, input: input, identity: identity)
        return try ProductPagePlan.create(.init(createdAt: ISO8601DateFormatter().string(from: at), appID: appID,
            operations: [.init(id: "review-screenshot", action: .uploadProductReviewScreenshot, reviewScreenshot: input)]))
    }
    public static func validate(client: ASCClient, input: ProductReviewScreenshot, identity: APICredentialIdentity?) async throws {
        try input.validate()
        guard identity == input.identity else { throw ProductReviewSnapshot.blocked("Screenshot signer differs from the sealed identity.") }
        let data = try file(input.path)
        guard Int64(data.count) == input.fileSize, digest(data) == input.sha256, checksum(data) == input.md5 else { throw ProductReviewSnapshot.blocked("Sealed screenshot file changed.") }
        let app = try await client.getApp(id: input.appID)
        let parents = try await ProductReviewWorkflow.ownedParents(client: client, appID: input.appID)
        guard app.id == input.appID, app.attributes?.bundleId == input.bundleID,
              parents[input.kind]?.contains(where: { $0.id == input.parentID }) == true else { throw ProductReviewSnapshot.blocked("Screenshot parent belongs to another app.") }
        guard try await client.productReviewScreenshot(kind: input.kind, parentID: input.parentID) == nil else {
            throw ProductReviewSnapshot.blocked("An existing review screenshot must be inspected; this plan does not replace or delete it.")
        }
    }
    public static func upload(client: ASCClient, input: ProductReviewScreenshot, transport: any BuildUploadBinaryTransporting,
                              beforeWrite: () throws -> Void, send: (() async throws -> Void) async throws -> Void,
                              progress: ([String: JSONValue]) throws -> Void) async throws {
        try beforeWrite()
        var reserved: ASCAssetLibraryResource?
        try await send { reserved = try await client.reserveProductReviewScreenshot(input) }
        guard let reservation = reserved else { throw ProductReviewSnapshot.blocked("Review screenshot reservation returned nothing; do not reserve again.") }
        guard reservation.type == input.kind.screenshotType, AssetLibraryPlan.validID(reservation.id) else {
            throw ProductReviewSnapshot.blocked("Review screenshot reservation did not return an exact ID; do not reserve again.")
        }
        var evidence: [String: JSONValue] = ["resource_id": .string(reservation.id), "stage": "reserved", "sha256": .string(input.sha256)]
        try progress(evidence)
        let observed = try await client.productReviewScreenshotByID(kind: input.kind, id: reservation.id)
        guard observed.id == reservation.id, observed.type == input.kind.screenshotType,
              observed.relationshipID(input.kind == .inAppPurchase ? "inAppPurchaseV2" : "subscription") == input.parentID,
              observed.attribute("fileName") == input.fileName else {
            throw ProductReviewSnapshot.blocked("Recorded screenshot reservation does not match its exact parent/file; no transfer was dispatched.")
        }
        let operations = try AppleUploadOperations.validated(.init(fileName: observed.attribute("fileName"),
            fileSize: AssetLibraryReference.integer(observed.attributes?["fileSize"]).map(Int64.init), operations: observed.uploadOperations()), expectedSize: input.fileSize)
        let sealedBytes = try file(input.path)
        guard digest(sealedBytes) == input.sha256 else { throw ProductReviewSnapshot.blocked("Screenshot changed after reservation.") }
        let checkedTransport = ProductReviewScreenshotBinary(base: transport, expected: sealedBytes)
        var completed: [JSONValue] = []
        for operation in operations {
            guard operation.method?.uppercased() == "PUT" else { throw ProductReviewSnapshot.blocked("Screenshot reservation returned a non-PUT transfer.") }
            let bytes = try file(input.path)
            guard digest(bytes) == input.sha256 else { throw ProductReviewSnapshot.blocked("Screenshot changed after reservation.") }
            evidence["stage"] = "dispatching_range"
            evidence["range_offset"] = operation.offset.map { .string(String($0)) }
            evidence["range_length"] = operation.length.map { .string(String($0)) }
            try progress(evidence)
            try beforeWrite()
            var part: [JSONValue] = []
            try await send { part = try await AppleUploadOperations.execute(operations: [operation], path: input.path, transport: checkedTransport) }
            guard part.allSatisfy({ value in
                guard case .object(let row) = value, case .int(let status)? = row["http_status"] else { return false }
                return (200...299).contains(status)
            }) else { throw OpsError(code: .transportError, message: "Screenshot transfer did not return a successful range response.") }
            completed += part
            evidence["stage"] = "range_uploaded"; evidence["completed_ranges"] = .array(completed)
            try progress(evidence)
        }
        evidence["stage"] = "committing"; try progress(evidence)
        try beforeWrite()
        try await send { _ = try await client.commitProductReviewScreenshot(input, id: reservation.id) }
        evidence["stage"] = "committed"; try progress(evidence)
    }
    public static func observe(client: ASCClient, input: ProductReviewScreenshot, evidence: [String: JSONValue]) async throws -> [String: JSONValue]? {
        guard case .string(let id)? = evidence["resource_id"] else { return nil }
        let image = try await client.productReviewScreenshotByID(kind: input.kind, id: id)
        let parentImage = try await client.productReviewScreenshot(kind: input.kind, parentID: input.parentID)
        guard image.id == id, image.type == input.kind.screenshotType, parentImage?.id == id,
              image.relationshipID(input.kind == .inAppPurchase ? "inAppPurchaseV2" : "subscription") == input.parentID,
              image.attribute("fileName") == input.fileName,
              AssetLibraryReference.integer(image.attributes?["fileSize"]).map(Int64.init) == input.fileSize,
              image.attribute("sourceFileChecksum")?.lowercased() == input.md5, ProductReviewWorkflow.screenshotReady(image) else { return nil }
        var result = evidence
        result["observation"] = "matched"; result["processing_state"] = "COMPLETE"
        return result
    }
}

private struct ProductReviewScreenshotBinary: BuildUploadBinaryTransporting {
    let base: any BuildUploadBinaryTransporting
    let expected: Data
    func upload(operation: ASCUploadOperation, bytes: Data) async throws -> BuildUploadBinaryResponse {
        guard let offset = operation.offset, let length = operation.length, offset >= 0, length > 0,
              offset <= Int64(expected.count), length <= Int64(expected.count) - offset,
              expected.subdata(in: Int(offset)..<Int(offset + length)) == bytes else {
            throw ProductReviewSnapshot.blocked("Screenshot bytes changed between hashing and transfer; no range was sent.")
        }
        return try await base.upload(operation: operation, bytes: bytes)
    }
}
