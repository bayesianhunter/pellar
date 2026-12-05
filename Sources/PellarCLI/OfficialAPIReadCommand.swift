import ArgumentParser
import PellarASC
import PellarCore
import CryptoKit
import Foundation

public struct OfficialAPIReadCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "read", abstract: "Explicitly perform one official read and save the raw response privately; never follows links or writes to ASC.")
    @OptionGroup public var global: GlobalOptions
    @Option(name: .long, help: "Project whose configured capability routes apply.") public var project: String?
    @OptionGroup public var credentials: ASCCredentialOptions
    @Option(name: .customLong("input"), help: "Absolute private JSON operation input; validated before credentials are resolved.") public var input: String
    @Option(name: .customLong("output"), help: "New absolute 0600 raw response file; may contain sensitive account data. Values are never echoed.") public var output: String
    public init() {}
    public func run() async throws {
        let value = try OfficialAPIInputFile.read(input)
        let builder = try OfficialAPICatalog.bundled().requestBuilder()
        let request = try builder.prepare(value)
        guard !request.isMutation else { throw OpsError(code: .authorizationError, message: "api read cannot execute mutations; use an exact authorized write workflow.") }
        guard output.hasPrefix("/") else { throw OpsError(code: .usageError, message: "API response output must be an absolute new file path.") }
        let url = URL(fileURLWithPath: output)
        guard !FileManager.default.fileExists(atPath: output) else { throw OpsError(code: .usageError, message: "Refusing to overwrite an API response artifact.") }
        try AssetLibraryFiles.prepareDirectory(url.deletingLastPathComponent())
        let transport: any ASCTransporting
        if let route = try ASCCommandSupport.nativeRouting(credentials: credentials, project: project, app: nil) { transport = route }
        else if let override = ASCOverrides.transport { transport = override }
        else {
            let resolved = try ASCCredentialsResolver.resolve(flags: credentials.flags(project: project, capability: KeyCapability(rawValue: value.operationID)))
            transport = URLSessionASCTransport(tokenProvider: ASCTokenProvider(credentials: resolved))
        }
        let result = try await OfficialAPIReadClient(transport: transport, builder: builder).read(value)
        guard try SecureLocalFile.publishPrivate(result.response.body, at: output, replacingExisting: false) else {
            throw OpsError(code: .configurationError, message: "API response output was occupied concurrently; refusing to overwrite it.")
        }
        let digest = SHA256.hash(data: result.response.body).map { String(format: "%02x", $0) }.joined()
        let omitted = Self.compatibleNullFields(in: result, builder: builder)
        let validation = omitted.isEmpty ? result.schemaValidation : "passed_with_compatibility"
        var data: [String: JSONValue] = [
            "operationID": .string(request.operationID), "requestSHA256": .string(try request.requestSHA256),
            "httpStatus": .int(result.response.statusCode), "responseBytes": .int(result.response.body.count),
            "responseSHA256": .string(digest), "schemaValidation": .string(validation),
            "output": .string(output), "networkRequests": true, "remoteWrites": false,
            "automaticPagination": false,
        ]
        var human = ["Saved one official read privately to \(output). Response schema validation is \(validation)."]
        if !omitted.isEmpty {
            data["schemaCompatibility"] = ["omittedNullFields": .array(omitted.map(JSONValue.string))]
            human.append("The response schema was checked with these null fields omitted: \(omitted.joined(separator: ", ")).")
        }
        ASCCommandSupport.emit(subcommand: "api read", data: data, human: human)
    }

    private static func compatibleNullFields(in result: OfficialAPIReadClient.Result, builder: OpenAPIRequestBuilder) -> [String] {
        guard result.schemaValidation == "failed", result.request.operationID == "apps_getInstance", result.response.statusCode == 200,
              let contentType = result.response.headers.first(where: { $0.key.lowercased() == "content-type" })?.value,
              case .object(var document)? = try? CanonicalJSON.value(from: result.response.body),
              case .object(var app)? = document["data"], case .object(var attributes)? = app["attributes"] else { return [] }

        // Apple sometimes includes unset app URLs and URL versions as null even when its schema only allows omitting them.
        let fields = ["accessibilityUrl", "subscriptionStatusUrl", "subscriptionStatusUrlForSandbox",
                      "subscriptionStatusUrlVersion", "subscriptionStatusUrlVersionForSandbox"]
        let omitted = fields.filter { attributes[$0] == .null }
        guard !omitted.isEmpty else { return [] }
        for field in omitted { attributes.removeValue(forKey: field) }
        app["attributes"] = .object(attributes)
        document["data"] = .object(app)
        do {
            try builder.validateJSONResponse(.object(document), operationID: result.request.operationID,
                statusCode: result.response.statusCode, contentType: contentType)
        } catch { return [] }
        return omitted.map { "/data/attributes/" + $0 }
    }
}
