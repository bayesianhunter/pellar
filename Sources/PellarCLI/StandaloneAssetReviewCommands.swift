import ArgumentParser
import Foundation
import PellarASC
import PellarCore
import PellarExecution

public struct AssetLibraryReviewPrepareCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "review-prepare",
        abstract: "Read and seal an independent review plan for exact unplaced assets; sends no writes.")
    @OptionGroup public var global: GlobalOptions
    @OptionGroup public var credentials: ASCCredentialOptions
    @Option(name: .customLong("app"), help: "Exact app ID that owns the assets.") public var appID: String
    @Option(name: .long, help: "Review platform: IOS, MAC_OS, TV_OS or VISION_OS.") public var platform: String
    @Option(name: .customLong("review-version"), help: "Exact currently live version ID on this app/platform; first-version review is excluded.") public var reviewVersion: String
    @Option(name: .long, help: "Exact image asset ID; repeat for each image.") public var image: [String] = []
    @Option(name: .long, help: "Exact video asset ID; repeat for each video.") public var video: [String] = []
    @Option(name: .long, help: "Optional immutable plan path; otherwise use private product-pages storage keyed by the full plan hash.") public var output: String?
    public init() {}
    public func run() async throws {
        guard !image.isEmpty || !video.isEmpty, image.count + video.count <= 20 else {
            throw OpsError(code: .usageError, message: "Select 1...20 exact image/video asset IDs.")
        }
        let plan = try await StandaloneAssetReview.prepare(client: ASCCommandSupport.makeClient(credentials: credentials),
            appID: appID, platform: platform, versionID: reviewVersion, images: image, videos: video, at: Date())
        let location = try ManagedArtifacts.publishPlan(plan, lane: .productPages, planHash: plan.planHash, output: output,
            context: ManagedArtifacts.credentialArguments(credentials))
        ASCCommandSupport.emit(subcommand: "asset-library review-prepare", data: [
            "plan": try JSONValue.fromEncodable(plan), "artifacts": location.json, "networkWrites": false,
            "preview": .array(ProductPagePreview.lines(plan).map(JSONValue.string)),
            "nextAction": ManagedArtifacts.next(ManagedArtifacts.command(lane: .productPages, group: "plan", verb: "show", location: location)),
        ], human: ProductPagePreview.lines(plan) + ["Prepared only; use product-pages plan/run for exact authorization and execution."])
    }
}

public struct AssetLibraryReviewStatusCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "review-status",
        abstract: "Observe the exact recorded asset review submission and approval states; no writes or publication.")
    @OptionGroup public var global: GlobalOptions
    @OptionGroup public var credentials: ASCCredentialOptions
    @OptionGroup public var selection: ManagedArtifactOptions
    public init() {}
    public func run() async throws {
        let location = try selection.resolve(lane: .productPages, context: ManagedArtifacts.credentialArguments(credentials))
        let plan = try ProductPageFiles.readPlan(URL(fileURLWithPath: location.planPath))
        let journal = try ProductPageJournalStore(url: URL(fileURLWithPath: location.journalPath)).load(plan: plan)
        var result = try await StandaloneAssetReview.status(client: ASCCommandSupport.makeClient(credentials: credentials),
            plan: plan, journal: journal)
        result["artifacts"] = location.json
        result["nextAction"] = .object(["kind": "blocked", "reason": "Review approval and a separately authorized placement are different business steps; select the next exact scope after observation."])
        result["continuations"] = .object(["status": .array((["pellar", "asset-library", "review-status", "--plan", location.planPath,
            "--journal", location.journalPath] + ManagedArtifacts.credentialArguments(credentials)).map(JSONValue.string))])
        ASCCommandSupport.emit(subcommand: "asset-library review-status", data: result,
            human: ["Recorded submission and per-asset review states read; approval and customer publication remain separate."])
    }
}
