import PellarCore
import Foundation

extension ASCClient {
    public func getBetaGroup(id: String) async throws -> ASCBetaGroupResource {
        try await fetchSingle(path: "/v1/betaGroups/\(id)", query: ["include": "app"])
    }

    public func listBetaGroups(
        appID: String,
        limit: Int,
        cursor: String?
    ) async throws -> (items: [ASCBetaGroupResource], pagination: ASCPagination) {
        try await fetchPages(
            path: "/v1/apps/\(appID)/betaGroups",
            baseQuery: [:],
            limit: limit,
            cursor: cursor
        )
    }

    public func listBuildIDs(betaGroupID: String) async throws -> [ASCResourceLinkage] {
        try await fetchAll(
            path: "/v1/betaGroups/\(betaGroupID)/relationships/builds",
            bound: Int.max,
            incomplete: OpsError(code: .remoteStateError, message: "Group-build relationships exceed the complete read bound; absence is unproven.")
        )
    }

    public func addBuild(id buildID: String, toBetaGroupID groupID: String) async throws {
        let body = try Self.jsonBody([
            "data": [["type": "builds", "id": buildID]]
        ])
        _ = try await sendExpectingSuccess(
            ASCRequest(
                method: "POST",
                path: "/v1/betaGroups/\(groupID)/relationships/builds",
                body: body
            )
        )
    }

    public func listBetaReviewSubmissions(buildID: String) async throws
        -> [ASCBetaAppReviewSubmissionResource]
    {
        try await fetchAll(
            path: "/v1/betaAppReviewSubmissions",
            query: ["filter[build]": buildID, "include": "build"],
            incomplete: OpsError(code: .remoteStateError, message: "Beta Review submissions exceed the complete read bound; uniqueness is unproven.")
        )
    }

    public func getBuildBetaDetail(buildID: String) async throws -> ASCBuildBetaDetailResource {
        let detail: ASCBuildBetaDetailResource = try await fetchSingle(
            path: "/v1/builds/\(buildID)/buildBetaDetail", query: ["include": "build"]
        )
        guard detail.relationships?.build?.data == nil, !detail.id.isEmpty else { return detail }
        // ASC can return a null included build while the relationship endpoint has its linkage.
        let path = "/v1/buildBetaDetails/\(detail.id)/relationships/build"
        let response = try await sendExpectingSuccess(.init(path: path))
        let linkage = try JSONDecoder().decode(ASCToOneRelationship.self, from: response.body)
        guard linkage.data == ASCResourceLinkage(type: "builds", id: buildID) else { return detail }
        return .init(id: detail.id, attributes: detail.attributes, relationships: .init(build: linkage))
    }

    public func getBetaReviewSubmissionLinkage(buildID: String) async throws -> ASCToOneRelationship {
        let path = "/v1/builds/\(buildID)/relationships/betaAppReviewSubmission"
        let response = try await transport.send(.init(path: path))
        guard (200...299).contains(response.statusCode) else {
            throw Self.classify(.init(statusCode: response.statusCode), path: path)
        }
        return try JSONDecoder().decode(ASCToOneRelationship.self, from: response.body)
    }

    public func createBetaReviewSubmission(buildID: String) async throws
        -> ASCBetaAppReviewSubmissionResource
    {
        let body = try Self.jsonBody([
            "data": [
                "type": "betaAppReviewSubmissions",
                "relationships": [
                    "build": ["data": ["type": "builds", "id": buildID]]
                ],
            ]
        ])
        return try await sendAndDecodeSingle(
            ASCRequest(method: "POST", path: "/v1/betaAppReviewSubmissions", body: body)
        )
    }

    public func getBetaAppReviewDetail(appID: String) async throws
        -> ASCBetaAppReviewDetailResource
    {
        try await fetchSingle(path: "/v1/apps/\(appID)/betaAppReviewDetail")
    }

    public func updateBetaAppReviewDetail(
        id: String,
        contactFirstName: String,
        contactLastName: String,
        contactEmail: String,
        contactPhone: String,
        notes: String,
        demoAccountRequired: Bool,
        demoAccountName: String?,
        demoAccountPassword: String?
    ) async throws -> ASCBetaAppReviewDetailResource {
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
            attributes["demoAccountName"] = NSNull()
            attributes["demoAccountPassword"] = NSNull()
        }
        let body = try Self.jsonBody([
            "data": [
                "type": "betaAppReviewDetails",
                "id": id,
                "attributes": attributes,
            ]
        ])
        return try await sendAndDecodeSingle(
            ASCRequest(method: "PATCH", path: "/v1/betaAppReviewDetails/\(id)", body: body)
        )
    }

    public func listBetaBuildLocalizations(buildID: String) async throws
        -> [ASCBetaBuildLocalizationResource]
    {
        try await fetchAll(
            path: "/v1/builds/\(buildID)/betaBuildLocalizations",
            incomplete: OpsError(code: .remoteStateError, message: "Beta build localizations exceed the complete read bound; scope is unproven.")
        )
    }

    public func createBetaBuildLocalization(
        buildID: String,
        locale: String,
        whatsNew: String
    ) async throws -> ASCBetaBuildLocalizationResource {
        let body = try Self.jsonBody([
            "data": [
                "type": "betaBuildLocalizations",
                "attributes": ["locale": locale, "whatsNew": whatsNew],
                "relationships": [
                    "build": ["data": ["type": "builds", "id": buildID]]
                ],
            ]
        ])
        return try await sendAndDecodeSingle(
            ASCRequest(method: "POST", path: "/v1/betaBuildLocalizations", body: body)
        )
    }

    public func updateBetaBuildLocalization(id: String, whatsNew: String) async throws
        -> ASCBetaBuildLocalizationResource
    {
        let body = try Self.jsonBody([
            "data": [
                "type": "betaBuildLocalizations",
                "id": id,
                "attributes": ["whatsNew": whatsNew],
            ]
        ])
        return try await sendAndDecodeSingle(
            ASCRequest(method: "PATCH", path: "/v1/betaBuildLocalizations/\(id)", body: body)
        )
    }

    public func listBetaAppLocalizations(appID: String) async throws
        -> [ASCBetaAppLocalizationResource]
    {
        try await fetchAll(
            path: "/v1/apps/\(appID)/betaAppLocalizations",
            incomplete: OpsError(code: .remoteStateError, message: "Beta app localizations exceed the complete read bound; scope is unproven.")
        )
    }
}
