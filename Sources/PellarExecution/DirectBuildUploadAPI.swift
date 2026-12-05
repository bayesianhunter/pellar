import PellarASC
import PellarCore
import Foundation

/// Fixtureable vertical for Apple's App Store Connect Build Upload API.
/// The signed ASC control plane and pre-signed binary data plane stay
/// separate so JWT authorization is never attached to upload-operation URLs.
public protocol BuildUploadAPIClienting: Sendable {
    func createBuildUpload(
        appID: String,
        marketingVersion: String,
        buildNumber: String,
        platform: String
    ) async throws -> ASCBuildUploadResource
    func reserveBuildUploadFile(
        buildUploadID: String,
        fileName: String,
        fileSize: Int64,
        uti: String,
        assetType: String
    ) async throws -> ASCBuildUploadFileResource
    func commitBuildUploadFile(id: String) async throws
        -> ASCBuildUploadFileResource
    func listBuildUploads(
        appID: String,
        marketingVersion: String,
        buildNumber: String
    ) async throws -> [ASCBuildUploadResource]
    func getBuildUpload(id: String) async throws -> ASCBuildUploadResource
    func listBuildUploadFiles(uploadID: String) async throws -> [ASCBuildUploadFileResource]
    func getBuild(id: String) async throws -> ASCBuildResource
}

public struct ASCBuildUploadAPIClient: BuildUploadAPIClienting, Sendable {
    private let client: ASCClient

    public init(client: ASCClient) { self.client = client }

    public func createBuildUpload(
        appID: String,
        marketingVersion: String,
        buildNumber: String,
        platform: String
    ) async throws -> ASCBuildUploadResource {
        try await client.createBuildUpload(
            appID: appID,
            marketingVersion: marketingVersion,
            buildNumber: buildNumber,
            platform: platform
        )
    }

    public func reserveBuildUploadFile(
        buildUploadID: String,
        fileName: String,
        fileSize: Int64,
        uti: String,
        assetType: String
    ) async throws -> ASCBuildUploadFileResource {
        try await client.reserveBuildUploadFile(
            buildUploadID: buildUploadID,
            fileName: fileName,
            fileSize: fileSize,
            uti: uti,
            assetType: assetType
        )
    }

    public func commitBuildUploadFile(id: String) async throws
        -> ASCBuildUploadFileResource
    {
        try await client.commitBuildUploadFile(id: id)
    }

    public func listBuildUploads(
        appID: String,
        marketingVersion: String,
        buildNumber: String
    ) async throws -> [ASCBuildUploadResource] {
        try await client.listBuildUploads(
            appID: appID,
            marketingVersion: marketingVersion,
            buildNumber: buildNumber
        ).items
    }

    public func listBuildUploadFiles(uploadID: String) async throws -> [ASCBuildUploadFileResource] {
        try await client.listBuildUploadFiles(uploadID: uploadID)
    }

    public func getBuildUpload(id: String) async throws -> ASCBuildUploadResource {
        try await client.getBuildUpload(id: id)
    }

    public func getBuild(id: String) async throws -> ASCBuildResource {
        try await client.getBuild(id: id)
    }
}

public struct BuildUploadBinaryResponse: Equatable, Sendable {
    public let statusCode: Int
    public let entityTag: String?

    public init(statusCode: Int, entityTag: String? = nil) {
        self.statusCode = statusCode
        self.entityTag = entityTag
    }
}

public protocol BuildUploadBinaryTransporting: Sendable {
    func upload(
        operation: ASCUploadOperation,
        bytes: Data
    ) async throws -> BuildUploadBinaryResponse
}

public struct BuildUploadBinaryTransportConfiguration: Equatable, Sendable {
    public static let defaultRequestTimeoutSeconds: TimeInterval = 30 * 60
    public static let standard = BuildUploadBinaryTransportConfiguration(
        validatedRequestTimeoutSeconds: defaultRequestTimeoutSeconds
    )

    public let requestTimeoutSeconds: TimeInterval

    public init(requestTimeoutSeconds: TimeInterval) throws {
        guard requestTimeoutSeconds.isFinite, requestTimeoutSeconds > 0 else {
            throw ReleasePlanValidationError(issues: [
                "Build Upload data-plane request timeout must be finite and positive"
            ])
        }
        self.requestTimeoutSeconds = requestTimeoutSeconds
    }

    private init(validatedRequestTimeoutSeconds: TimeInterval) {
        self.requestTimeoutSeconds = validatedRequestTimeoutSeconds
    }
}

/// Real data-plane transport for Apple's pre-signed upload descriptors. It
/// uses exactly the descriptor's URL, method, and headers and never receives
/// an ASC token provider. Errors and return values intentionally omit URL and
/// header values so signed query material cannot reach journals.
public final class URLSessionBuildUploadBinaryTransport: BuildUploadBinaryTransporting {
    private let configuration: BuildUploadBinaryTransportConfiguration
    private let session: URLSession

    public init(
        configuration: BuildUploadBinaryTransportConfiguration = .standard,
        session: URLSession = StatelessHTTP.session
    ) {
        self.configuration = configuration
        self.session = session
    }

    public func upload(
        operation: ASCUploadOperation,
        bytes: Data
    ) async throws -> BuildUploadBinaryResponse {
        let request = try makeURLRequest(operation: operation, bytes: bytes)
        let response: URLResponse
        do {
            (_, response) = try await session.data(for: request, delegate: RefuseHTTPRedirects.shared)
        } catch {
            throw OpsError(
                code: .transportError,
                message: "Pre-signed Build Upload operation failed at the network boundary.",
                details: ["partNumber": operation.partNumber.map(JSONValue.uploadInt64) ?? .null]
            )
        }
        guard let http = response as? HTTPURLResponse else {
            throw OpsError(
                code: .transportError,
                message: "Pre-signed Build Upload operation returned a non-HTTP response."
            )
        }
        if http.statusCode == 429 {
            throw Self.rateLimitError(http)
        }
        guard (200...299).contains(http.statusCode) else {
            throw OpsError(
                code: .transportError,
                message: "Pre-signed Build Upload operation returned HTTP \(http.statusCode).",
                details: [
                    "httpStatus": .int(http.statusCode),
                    "partNumber": operation.partNumber.map(JSONValue.uploadInt64) ?? .null,
                ]
            )
        }
        return BuildUploadBinaryResponse(
            statusCode: http.statusCode,
            entityTag: http.value(forHTTPHeaderField: "ETag")
        )
    }

    static func rateLimitError(_ response: HTTPURLResponse, now: Date = Date()) -> OpsError {
        let delay = response.value(forHTTPHeaderField: "Retry-After")
            .flatMap { ASCClient.retryAfterSeconds(header: $0, now: now) } ?? 30
        return OpsError(code: .rateLimited, message: "Pre-signed upload operation was rate limited.",
                        details: ["httpStatus": .int(429), "retryAfterSeconds": .int(delay)])
    }

    /// Pure request construction keeps timeout/method/header behavior
    /// fixture-testable without contacting a pre-signed endpoint.
    public func makeURLRequest(
        operation: ASCUploadOperation,
        bytes: Data
    ) throws -> URLRequest {
        guard let rawURL = operation.url, let url = URL(string: rawURL), url.scheme == "https",
            let method = operation.method?.trimmingCharacters(in: .whitespacesAndNewlines),
            !method.isEmpty
        else {
            throw ReleasePlanValidationError(issues: [
                "Apple upload operation is missing an HTTPS URL or HTTP method"
            ])
        }
        var request = URLRequest(
            url: url,
            timeoutInterval: configuration.requestTimeoutSeconds
        )
        request.httpMethod = method
        request.httpBody = bytes
        for header in operation.requestHeaders ?? [] {
            guard let name = header.name, !name.isEmpty, let value = header.value else {
                throw ReleasePlanValidationError(issues: [
                    "Apple upload operation contains an incomplete required header"
                ])
            }
            request.addValue(value, forHTTPHeaderField: name)
        }
        return request
    }
}

public struct DirectBuildUploadAPIUploader: OfficialBuildUploading, Sendable {
    public let seam: OfficialUploadSeam = .buildUploadAPIPending

    private let api: any BuildUploadAPIClienting
    private let binaryTransport: any BuildUploadBinaryTransporting
    private let observer: any ASCRemoteBuildObserving
    private let now: @Sendable () -> Date

    public init(
        api: any BuildUploadAPIClienting,
        binaryTransport: any BuildUploadBinaryTransporting,
        observer: any ASCRemoteBuildObserving,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.api = api
        self.binaryTransport = binaryTransport
        self.observer = observer
        self.now = now
    }

    public func validate(
        plan: ReleasePlan,
        fingerprint: ReleaseArtifactFingerprint,
        attemptID: String
    ) async -> OfficialUploadValidation {
        do {
            try fingerprint.validate(against: plan)
            let size = try AppleUploadOperations.fileSize(path: fingerprint.path)
            guard size > 0 else {
                throw ReleasePlanValidationError(issues: ["IPA must be non-empty"])
            }
            return .init(
                state: .validated,
                evidence: [
                    ReleaseEvidenceKey.attemptID: .string(attemptID),
                    "validation_scope": .string("local_typed_artifact_preflight"),
                    "official_upload_seam_status": .string(seam.status.rawValue),
                ],
                message: "Local typed artifact preflight passed; Apple server validation begins after commit."
            )
        } catch {
            return .init(
                state: .rejected,
                evidence: ["validation_scope": .string("local_typed_artifact_preflight")],
                message: error.localizedDescription
            )
        }
    }

    public func upload(
        plan: ReleasePlan,
        fingerprint: ReleaseArtifactFingerprint,
        attemptID: String,
        existingBuildUploadID: String? = nil
    ) async -> OfficialUploadSubmission {
        var evidence: [String: JSONValue] = [
            ReleaseEvidenceKey.attemptID: .string(attemptID),
            "checksum_algorithm": .string("SHA_256"),
            "checksum_sha256": .string(fingerprint.sha256),
            "official_upload_seam_status": .string(seam.status.rawValue),
        ]
        // Counted immediately before each write call, so a failure with the
        // count still at zero sent nothing and one at one names the failing
        // call as this attempt's first write.
        var writesSent = 0
        do {
            let size = try AppleUploadOperations.fileSize(path: fingerprint.path)
            let upload: ASCBuildUploadResource
            if let existingBuildUploadID {
                upload = try await api.getBuildUpload(id: existingBuildUploadID)
                guard upload.attributes?.cfBundleShortVersionString
                        == plan.release.marketingVersion,
                      upload.attributes?.cfBundleVersion == plan.release.build,
                      upload.attributes?.platform == "IOS",
                      upload.attributes?.state?.state == "AWAITING_UPLOAD",
                      upload.relationships?.build?.data?.id == nil else {
                    throw ReleasePlanValidationError(issues: [
                        "Xcode export Build Upload reservation is no longer empty or does not match the immutable plan"
                    ])
                }
                // `getBuildUpload` is fetched by ID, so unlike the app-scoped
                // create path nothing else proves the reservation belongs to
                // this app. Apple may omit the relationship; when it is
                // present it must match exactly.
                if let ownerAppID = upload.relationships?.app?.data?.id,
                   ownerAppID != plan.app.id {
                    throw ReleasePlanValidationError(issues: [
                        "Xcode export Build Upload reservation belongs to a different app"
                    ])
                }
                evidence["build_upload_reused"] = .bool(true)
            } else {
                writesSent += 1
                upload = try await api.createBuildUpload(
                    appID: plan.app.id,
                    marketingVersion: plan.release.marketingVersion,
                    buildNumber: plan.release.build,
                    platform: "IOS"
                )
                evidence["build_upload_reused"] = .bool(false)
            }
            evidence[ReleaseEvidenceKey.buildUploadID] = .string(upload.id)
            evidence["build_upload_created_at"] = upload.attributes?.createdDate.map(JSONValue.string) ?? .null
            // Supersede any older 429 proof before this new reserve attempt.
            evidence["reserve_definitively_rejected"] = false

            writesSent += 1
            let file = try await api.reserveBuildUploadFile(
                buildUploadID: upload.id,
                fileName: URL(fileURLWithPath: fingerprint.path).lastPathComponent,
                fileSize: size,
                uti: "com.apple.ipa",
                assetType: "ASSET"
            )
            evidence["build_upload_file_id"] = .string(file.id)
            let operations = try AppleUploadOperations.validated(
                .init(
                    fileName: file.attributes?.fileName,
                    fileSize: file.attributes?.fileSize,
                    operations: file.attributes?.uploadOperations ?? []
                ),
                expectedSize: size
            )
            evidence["upload_operation_count"] = .int(operations.count)
            writesSent += 1
            evidence["upload_operations"] = .array(
                try await AppleUploadOperations.execute(
                    operations: operations,
                    path: fingerprint.path,
                    transport: binaryTransport
                )
            )
            _ = try await api.commitBuildUploadFile(id: file.id)
            evidence["build_upload_file_committed"] = .bool(true)
            return .init(
                state: .accepted,
                evidence: evidence,
                message: "Build Upload file reserved, uploaded through Apple descriptors, and committed."
            )
        } catch {
            if let delay = ReleaseRateLimit.delay(error) {
                if evidence[ReleaseEvidenceKey.buildUploadID] == nil {
                    return .init(state: .deferred, evidence: ["retryAfterSeconds": .int(delay)])
                }
                if evidence["build_upload_file_id"] == nil {
                    evidence["reserve_definitively_rejected"] = true
                }
                evidence.merge(RetryDeadline(seconds: delay, after: now()).evidence(.epoch)) { _, new in new }
            }
            evidence["failure_phase"] = evidence["build_upload_file_id"] == nil
                ? (evidence[ReleaseEvidenceKey.buildUploadID] == nil ? .string("create") : .string("reserve"))
                : .string("upload_or_commit")
            if writesSent == 0 {
                evidence.merge(DurableErrorSummary.evidence(for: error)) { _, new in new }
                return .init(
                    state: .rejected,
                    evidence: evidence,
                    message: "No Build Upload write was sent: \(DurableErrorSummary.message(for: error))",
                    recoverySuggestion: existingBuildUploadID == nil
                        ? "Repair the reported condition, then resume with a current exact upload authorization."
                        : "Read the adopted Build Upload \(existingBuildUploadID ?? "") and correct the authorization's adoptExistingBuildUploadID, then resume."
                )
            }
            if let rejection = ASCWriteRejection(error), evidence["build_upload_file_id"] == nil {
                evidence["http_status"] = .int(rejection.status)
                let codes = (error as? OpsError).map(ASCWriteRejection.appleCodes) ?? []
                if !codes.isEmpty { evidence["apple_error_codes"] = .array(codes.map(JSONValue.string)) }
                let appleCodes = codes.isEmpty ? "" : " (Apple error codes: \(codes.joined(separator: ", ")))"
                // A refused reservation did nothing to its parent, so it may be
                // retried on that exact parent once repaired — whether this
                // attempt created the parent or adopted it.
                if evidence[ReleaseEvidenceKey.buildUploadID] != nil {
                    evidence["reserve_definitively_rejected"] = true
                    return .init(
                        state: .unknown,
                        evidence: evidence,
                        message: "App Store Connect refused the Build Upload file reservation (HTTP \(rejection.status)); the Build Upload holds no file from this attempt.",
                        recoverySuggestion: {
                            let repair = if case .credentials = rejection {
                                ASCWriteRejection.credentialRecovery
                            } else {
                                "Read the exact recorded Build Upload and its files; resume retries the reservation only on that parent while it is empty."
                            }
                            return "\(repair) If the refusal repeats after the repair, this run cannot reserve on that parent: prepare a new plan, with a higher build number if Apple keeps the Build Upload."
                        }()
                    )
                }
                switch rejection {
                case .credentials:
                    return .init(
                        state: .rejected,
                        evidence: evidence,
                        message: "App Store Connect refused the first Build Upload write (HTTP \(rejection.status)); nothing was created.",
                        recoverySuggestion: ASCWriteRejection.credentialRecovery
                    )
                case .conflict(let codes):
                    let relationship = codes.contains { $0.hasPrefix("ENTITY_ERROR.RELATIONSHIP") }
                    return .init(
                        state: .rejected,
                        evidence: evidence,
                        message: "App Store Connect refused the Build Upload create for \(plan.release.marketingVersion) (\(plan.release.build)) with HTTP 409\(appleCodes); this attempt created nothing.",
                        recoverySuggestion: relationship
                            ? "Apple refused the plan's app: read it with this API key. If the key cannot see it, fix the key's app access and resume; if the plan names the wrong app, prepare a new plan."
                            : "List this app's Build Uploads for that version and build. If one is this release, authorize adoption of its exact ID (binding.adoptExistingBuildUploadID) and resume; otherwise resolve what Apple's codes name and resume, or prepare a new plan with a higher build number."
                    )
                case .refused:
                    return .init(
                        state: .failed,
                        evidence: evidence,
                        message: "App Store Connect refused the Build Upload create (HTTP \(rejection.status)) for this plan's app, version and build; a retry is refused identically."
                    )
                case .other:
                    // The create is the attempt's first write, so a received
                    // refusal closes it and resume can retry.
                    return .init(
                        state: .rejected,
                        evidence: evidence,
                        message: "App Store Connect refused the Build Upload create (HTTP \(rejection.status)); this request created nothing.",
                        recoverySuggestion: "Fix the cause in the reported error, then resume with a current exact upload authorization; if the refusal repeats, prepare a new plan."
                    )
                }
            }
            return .init(
                state: .unknown,
                evidence: evidence,
                message: "Direct Build Upload API returned an ambiguous partial result: \(error.localizedDescription)"
            )
        }
    }

    /// A definitive 429 proves the reserve request was rejected. An empty
    /// relationship alone never supplies that proof for a lost response.
    func pendingReserve(plan: ReleasePlan, fingerprint: ReleaseArtifactFingerprint,
                        context: ReleaseObservationContext) async throws -> String? {
        guard context.attemptEvidence["reserve_definitively_rejected"] == true,
              context.attemptEvidence["failure_phase"] == "reserve",
              context.attemptEvidence["checksum_sha256"] == .string(fingerprint.sha256),
              case .string(let parent)? = context.attemptEvidence[ReleaseEvidenceKey.buildUploadID] else { return nil }
        let scoped = try await api.listBuildUploads(appID: plan.app.id, marketingVersion: plan.release.marketingVersion,
                                                    buildNumber: plan.release.build)
        guard scoped.filter({ $0.id == parent }).count == 1,
              let resource = scoped.first(where: { $0.id == parent }),
              resource.attributes?.state?.state == "AWAITING_UPLOAD", resource.relationships?.build?.data == nil,
              resource.attributes?.platform == "IOS", resource.attributes?.cfBundleVersion == plan.release.build,
              resource.attributes?.cfBundleShortVersionString == plan.release.marketingVersion,
              try await api.listBuildUploadFiles(uploadID: parent).isEmpty else { return nil }
        return parent
    }

    /// Read the app-scoped reservation and its file relationship before sending any
    /// bytes. A filename, build number, empty list or approximate creation time cannot establish ownership.
    func pendingFile(plan: ReleasePlan, fingerprint: ReleaseArtifactFingerprint,
                     context: ReleaseObservationContext) async throws -> ASCBuildUploadFileResource? {
        guard case .string(let parent)? = context.attemptEvidence[ReleaseEvidenceKey.buildUploadID],
              case .string(let id)? = context.attemptEvidence["build_upload_file_id"],
              context.attemptEvidence["checksum_sha256"] == .string(fingerprint.sha256),
              context.attemptEvidence["failure_phase"] == "upload_or_commit",
              context.attemptEvidence["build_upload_file_committed"] != true else { return nil }
        let scoped = try await api.listBuildUploads(appID: plan.app.id, marketingVersion: plan.release.marketingVersion,
                                                   buildNumber: plan.release.build)
        guard let resource = scoped.first(where: { $0.id == parent }),
              resource.attributes?.state?.state == "AWAITING_UPLOAD", resource.relationships?.build?.data == nil,
              resource.attributes?.platform == "IOS", resource.attributes?.cfBundleVersion == plan.release.build,
              resource.attributes?.cfBundleShortVersionString == plan.release.marketingVersion else { return nil }
        let files = try await api.listBuildUploadFiles(uploadID: parent)
        guard files.count == 1, let file = files.first, file.id == id,
              file.attributes?.assetType == "ASSET", file.attributes?.uti == "com.apple.ipa",
              file.attributes?.fileName == URL(fileURLWithPath: fingerprint.path).lastPathComponent,
              file.attributes?.fileSize == (try AppleUploadOperations.fileSize(path: fingerprint.path)),
              file.attributes?.assetDeliveryState?.state == "AWAITING_UPLOAD" else { return nil }
        return file
    }

    func finishPendingFile(plan: ReleasePlan, fingerprint: ReleaseArtifactFingerprint,
                           context: ReleaseObservationContext) async -> ReleaseStepApplication {
        do {
            guard let file = try await pendingFile(plan: plan, fingerprint: fingerprint, context: context) else {
                return .init(state: .unknown, recoverySuggestion: "Read the exact Build Upload and its file before resuming.")
            }
            if context.attemptEvidence["upload_operations"] == nil {
                let operations = try AppleUploadOperations.validated(.init(fileName: file.attributes?.fileName,
                    fileSize: file.attributes?.fileSize, operations: file.attributes?.uploadOperations ?? []),
                    expectedSize: try AppleUploadOperations.fileSize(path: fingerprint.path))
                guard operations.allSatisfy({ $0.method == "PUT" }) else {
                    return .init(state: .unknown, recoverySuggestion: "Inspect the upload methods on the recorded file.")
                }
                _ = try await AppleUploadOperations.execute(operations: operations, path: fingerprint.path, transport: binaryTransport)
            }
            let committed = try await api.commitBuildUploadFile(id: file.id)
            guard committed.id == file.id else { return .init(state: .unknown, recoverySuggestion: "Read the exact file commit status.") }
            return .init(state: .accepted, evidence: ["build_upload_file_id": .string(file.id), "build_upload_file_committed": true])
        } catch {
            if let delay = ReleaseRateLimit.delay(error) {
                return .init(state: .unknown, evidence: RetryDeadline(seconds: delay, after: now()).evidence(.epoch),
                    recoverySuggestion: "Wait before rechecking the exact file.")
            }
            return .init(state: .unknown, recoverySuggestion: "Reconcile the original Build Upload file and current Apple upload descriptors.")
        }
    }

    public func observe(
        plan: ReleasePlan,
        fingerprint: ReleaseArtifactFingerprint,
        context: ReleaseObservationContext,
        authorizedAdoptionBuildUploadID: String?
    ) async throws -> OfficialRemoteBuildObservation {
        try await observer.observe(
            plan: plan,
            context: context,
            authorizedAdoptionBuildUploadID: authorizedAdoptionBuildUploadID
        )
    }}
