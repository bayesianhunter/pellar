import PellarCore
import Foundation

extension ASCClient {
    public func getAppStoreReviewDetail(versionID: String) async throws
        -> ASCAppStoreReviewDetailResource
    {
        try await fetchSingle(path: "/v1/appStoreVersions/\(versionID)/appStoreReviewDetail")
    }

    /// Callers decide whether a submission is open from this list, so it must
    /// be complete.
    public func listReviewSubmissions(appID: String) async throws
        -> [ASCReviewSubmissionResource]
    {
        let path = "/v1/apps/\(appID)/reviewSubmissions"
        return try await fetchAll(path: path, bound: Self.reviewSubmissionListCap, incomplete: OpsError(
            code: .remoteStateError,
            message: "App Store Connect listed more than \(Self.reviewSubmissionListCap) review submissions for \(path); refusing to decide from a partial list.",
            details: ["path": .string(path)]
        ))
    }
    static let reviewSubmissionListCap = 10_000

    public func listAppStoreReviewAttachments(
        reviewDetailID: String
    ) async throws -> [ASCAppStoreReviewAttachmentResource] {
        try await fetchPages(
            path: "/v1/appStoreReviewDetails/\(reviewDetailID)/appStoreReviewAttachments",
            baseQuery: [:], limit: 200, cursor: nil
        ).items
    }

    /// Returns the exact upload operations to perform before committing.
    public func reserveAppStoreReviewAttachment(
        reviewDetailID: String, fileName: String, fileSize: Int64
    ) async throws -> ASCAppStoreReviewAttachmentResource {
        let body = try Self.jsonBody([
            "data": [
                "type": "appStoreReviewAttachments",
                "attributes": ["fileName": fileName, "fileSize": fileSize],
                "relationships": [
                    "appStoreReviewDetail": [
                        "data": ["type": "appStoreReviewDetails", "id": reviewDetailID]
                    ]
                ],
            ]
        ])
        return try await sendAndDecodeSingle(
            ASCRequest(
                method: "POST", path: "/v1/appStoreReviewAttachments", body: body
            )
        )
    }

    public func commitAppStoreReviewAttachment(
        id: String, sourceFileChecksum: String
    ) async throws -> ASCAppStoreReviewAttachmentResource {
        let body = try Self.jsonBody([
            "data": [
                "type": "appStoreReviewAttachments",
                "id": id,
                "attributes": ["uploaded": true, "sourceFileChecksum": sourceFileChecksum],
            ]
        ])
        return try await sendAndDecodeSingle(
            ASCRequest(
                method: "PATCH", path: "/v1/appStoreReviewAttachments/\(id)", body: body
            )
        )
    }

    public func deleteAppStoreReviewAttachment(id: String) async throws {
        _ = try await sendExpectingSuccess(
            ASCRequest(method: "DELETE", path: "/v1/appStoreReviewAttachments/\(id)")
        )
    }

    /// Production review information. `updateBetaAppReviewDetail` writes a
    /// separate ASC record; the two must not be merged.
    public func updateAppStoreReviewDetail(
        id: String,
        contactFirstName: String,
        contactLastName: String,
        contactEmail: String,
        contactPhone: String,
        notes: String,
        demoAccountRequired: Bool,
        demoAccountName: String?,
        demoAccountPassword: String?
    ) async throws -> ASCAppStoreReviewDetailResource {
        var attributes: [String: Any] = [
            "contactFirstName": contactFirstName,
            "contactLastName": contactLastName,
            "contactEmail": contactEmail,
            "contactPhone": contactPhone,
            "notes": notes,
            "demoAccountRequired": demoAccountRequired,
        ]
        if demoAccountRequired {
            if let demoAccountName { attributes["demoAccountName"] = demoAccountName }
            if let demoAccountPassword { attributes["demoAccountPassword"] = demoAccountPassword }
        } else {
            // Omitted keys keep their stored values, which would leave the
            // previous release's reviewer credentials on the record.
            attributes["demoAccountName"] = NSNull()
            attributes["demoAccountPassword"] = NSNull()
        }
        let body = try Self.jsonBody([
            "data": ["type": "appStoreReviewDetails", "id": id, "attributes": attributes]
        ])
        return try await sendAndDecodeSingle(
            ASCRequest(method: "PATCH", path: "/v1/appStoreReviewDetails/\(id)", body: body)
        )
    }

    /// Marks a rejected item as addressed, which returns it to
    /// `READY_FOR_REVIEW` so the submission can be resent ("Update Review").
    /// Apple documents no semantics for `resolved`; callers prove the effect
    /// by reading the item back.
    public func resolveReviewSubmissionItem(
        id: String
    ) async throws -> ASCReviewSubmissionItemResource {
        let body = try Self.jsonBody([
            "data": [
                "type": "reviewSubmissionItems",
                "id": id,
                "attributes": ["resolved": true],
            ]
        ])
        return try await sendAndDecodeSingle(
            ASCRequest(method: "PATCH", path: "/v1/reviewSubmissionItems/\(id)", body: body)
        )
    }

    /// The only way to free a version from an `UNRESOLVED_ISSUES` submission:
    /// ASC refuses to add that version to a second submission.
    public func cancelReviewSubmission(id: String) async throws -> ASCReviewSubmissionResource {
        let body = try Self.jsonBody([
            "data": [
                "type": "reviewSubmissions",
                "id": id,
                "attributes": ["canceled": true],
            ]
        ])
        return try await sendAndDecodeSingle(
            ASCRequest(method: "PATCH", path: "/v1/reviewSubmissions/\(id)", body: body)
        )
    }

    public func createReviewSubmission(appID: String, platform: String) async throws
        -> ASCReviewSubmissionResource
    {
        let body = try Self.jsonBody([
            "data": [
                "type": "reviewSubmissions",
                "attributes": ["platform": platform],
                "relationships": ["app": ["data": ["type": "apps", "id": appID]]],
            ]
        ])
        return try await sendAndDecodeSingle(
            ASCRequest(method: "POST", path: "/v1/reviewSubmissions", body: body)
        )
    }

    public func listReviewSubmissionItems(submissionID: String) async throws
        -> [ASCReviewSubmissionItemResource]
    {
        try await fetchAll(
            path: "/v1/reviewSubmissions/\(submissionID)/items",
            // Without the include ASC returns `appStoreVersion` as links only,
            // so filtering on the version ID would wrongly find no item.
            query: ["include": "appStoreVersion"], bound: Self.reviewSubmissionListCap,
            incomplete: OpsError(code: .remoteStateError, message: "Review submission items are incomplete.",
                                 details: ["submissionID": .string(submissionID)])
        )
    }

    public func createReviewSubmissionItem(
        submissionID: String, appStoreVersionID: String
    ) async throws -> ASCReviewSubmissionItemResource {
        let body = try Self.jsonBody([
            "data": [
                "type": "reviewSubmissionItems",
                "relationships": [
                    "reviewSubmission": [
                        "data": ["type": "reviewSubmissions", "id": submissionID]
                    ],
                    "appStoreVersion": [
                        "data": ["type": "appStoreVersions", "id": appStoreVersionID]
                    ],
                ],
            ]
        ])
        return try await sendAndDecodeSingle(
            ASCRequest(method: "POST", path: "/v1/reviewSubmissionItems", body: body)
        )
    }

    public func submitReviewSubmission(id: String) async throws -> ASCReviewSubmissionResource {
        let body = try Self.jsonBody([
            "data": [
                "type": "reviewSubmissions", "id": id,
                "attributes": ["submitted": true],
            ]
        ])
        return try await sendAndDecodeSingle(
            ASCRequest(method: "PATCH", path: "/v1/reviewSubmissions/\(id)", body: body)
        )
    }
}
