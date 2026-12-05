import PellarASC
import PellarCore
import Foundation

public struct BetaReviewDetailUpdate: Sendable {
    public let contactFirstName: String
    public let contactLastName: String
    public let contactEmail: String
    public let contactPhone: String
    public let notes: String
    public let demoAccountRequired: Bool
    public let demoAccountName: String?
    public let demoAccountPassword: String?

    public init(
        contactFirstName: String,
        contactLastName: String,
        contactEmail: String,
        contactPhone: String,
        notes: String,
        demoAccountRequired: Bool,
        demoAccountName: String? = nil,
        demoAccountPassword: String? = nil
    ) {
        self.contactFirstName = contactFirstName
        self.contactLastName = contactLastName
        self.contactEmail = contactEmail
        self.contactPhone = contactPhone
        self.notes = notes
        self.demoAccountRequired = demoAccountRequired
        self.demoAccountName = demoAccountName
        self.demoAccountPassword = demoAccountPassword
    }
}

/// Resources are addressed by opaque ID only; there is deliberately no
/// list-builds-by-version fallback.
public protocol TestFlightASCClienting: Sendable {
    func getBuildUpload(id: String) async throws -> ASCBuildUploadResource
    func getBuild(id: String) async throws -> ASCBuildResource
    func getBetaGroup(id: String) async throws -> ASCBetaGroupResource
    func listBuildIDs(betaGroupID: String) async throws -> [ASCResourceLinkage]
    func addBuild(id: String, toBetaGroupID: String) async throws
    func listBetaReviewSubmissions(buildID: String) async throws
        -> [ASCBetaAppReviewSubmissionResource]
    func getBuildBetaDetail(buildID: String) async throws -> ASCBuildBetaDetailResource?
    func getBetaReviewSubmissionLinkage(buildID: String) async throws -> ASCToOneRelationship?
    func createBetaReviewSubmission(buildID: String) async throws
        -> ASCBetaAppReviewSubmissionResource
    func getBetaAppReviewDetail(appID: String) async throws -> ASCBetaAppReviewDetailResource
    func updateBetaAppReviewDetail(id: String, update: BetaReviewDetailUpdate) async throws
        -> ASCBetaAppReviewDetailResource
    func listBetaBuildLocalizations(buildID: String) async throws
        -> [ASCBetaBuildLocalizationResource]
    func createBetaBuildLocalization(buildID: String, locale: String, whatsNew: String) async throws
        -> ASCBetaBuildLocalizationResource
    func updateBetaBuildLocalization(id: String, whatsNew: String) async throws
        -> ASCBetaBuildLocalizationResource
    func listBetaAppLocalizations(appID: String) async throws
        -> [ASCBetaAppLocalizationResource]
}

public extension TestFlightASCClienting {
    func getBuildBetaDetail(buildID: String) async throws -> ASCBuildBetaDetailResource? { nil }
    func getBetaReviewSubmissionLinkage(buildID: String) async throws -> ASCToOneRelationship? { nil }
}

public struct ASCTestFlightAPIClient: TestFlightASCClienting, Sendable {
    private let client: ASCClient

    public init(client: ASCClient) { self.client = client }

    public func getBuildUpload(id: String) async throws -> ASCBuildUploadResource {
        try await client.getBuildUpload(id: id)
    }
    public func getBuild(id: String) async throws -> ASCBuildResource {
        try await client.getBuild(id: id)
    }
    public func getBetaGroup(id: String) async throws -> ASCBetaGroupResource {
        try await client.getBetaGroup(id: id)
    }
    public func listBuildIDs(betaGroupID: String) async throws -> [ASCResourceLinkage] {
        try await client.listBuildIDs(betaGroupID: betaGroupID)
    }
    public func addBuild(id: String, toBetaGroupID: String) async throws {
        try await client.addBuild(id: id, toBetaGroupID: toBetaGroupID)
    }
    public func listBetaReviewSubmissions(buildID: String) async throws
        -> [ASCBetaAppReviewSubmissionResource]
    {
        try await client.listBetaReviewSubmissions(buildID: buildID)
    }
    public func getBuildBetaDetail(buildID: String) async throws -> ASCBuildBetaDetailResource? {
        try await client.getBuildBetaDetail(buildID: buildID)
    }
    public func getBetaReviewSubmissionLinkage(buildID: String) async throws -> ASCToOneRelationship? {
        try await client.getBetaReviewSubmissionLinkage(buildID: buildID)
    }
    public func createBetaReviewSubmission(buildID: String) async throws
        -> ASCBetaAppReviewSubmissionResource
    {
        try await client.createBetaReviewSubmission(buildID: buildID)
    }
    public func getBetaAppReviewDetail(appID: String) async throws
        -> ASCBetaAppReviewDetailResource
    {
        try await client.getBetaAppReviewDetail(appID: appID)
    }
    public func updateBetaAppReviewDetail(id: String, update: BetaReviewDetailUpdate) async throws
        -> ASCBetaAppReviewDetailResource
    {
        try await client.updateBetaAppReviewDetail(
            id: id,
            contactFirstName: update.contactFirstName,
            contactLastName: update.contactLastName,
            contactEmail: update.contactEmail,
            contactPhone: update.contactPhone,
            notes: update.notes,
            demoAccountRequired: update.demoAccountRequired,
            demoAccountName: update.demoAccountName,
            demoAccountPassword: update.demoAccountPassword
        )
    }
    public func listBetaBuildLocalizations(buildID: String) async throws
        -> [ASCBetaBuildLocalizationResource]
    {
        try await client.listBetaBuildLocalizations(buildID: buildID)
    }
    public func createBetaBuildLocalization(buildID: String, locale: String, whatsNew: String) async throws
        -> ASCBetaBuildLocalizationResource
    {
        try await client.createBetaBuildLocalization(
            buildID: buildID, locale: locale, whatsNew: whatsNew
        )
    }
    public func updateBetaBuildLocalization(id: String, whatsNew: String) async throws
        -> ASCBetaBuildLocalizationResource
    {
        try await client.updateBetaBuildLocalization(id: id, whatsNew: whatsNew)
    }
    public func listBetaAppLocalizations(appID: String) async throws
        -> [ASCBetaAppLocalizationResource]
    {
        try await client.listBetaAppLocalizations(appID: appID)
    }
}
