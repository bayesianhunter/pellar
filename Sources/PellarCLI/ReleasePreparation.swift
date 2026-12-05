import PellarASC
import PellarCore
import PellarExecution
import Foundation

/// Shared preparation inputs, independent of command parsing. Preparing reads
/// Git, Xcode and ASC; only the returned value's writeFiles() persists output.
struct ReleasePreparation {
    let app: String
    let scheme: String
    var configuration = "Release"
    let projectDirectory: String
    let outputDirectory: String
    var productName: String?
    var teamID: String?
    var marketingVersion: String?
    var bundleIdentifier: String?
    var workspace: String?
    var projectPath: String?
    var betaReview = "none"
    var whatToTest: [String] = []
    var group: [String] = []
    var metadataAuthoring = "disabled"
    var appStoreSubmission = "none"
    var exportCompliance: String?
    var whatsNew: [String] = []
    /// An earlier marketing version whose live copy is read and sealed.
    var copyForwardFrom: String?
    var requirePersistedSourceBuild = false

    func prepare(
        runner: any CommandRunning = SwiftSubprocessCommandRunner(),
        observedIdentity: XcodeIdentity? = nil,
        predecessor: ResolvedPromotionPredecessor? = nil,
        remoteBuild: RemoteBuildReference? = nil,
        makeClient: () throws -> ASCClient
    ) async throws -> PreparedRelease {
        // Git first: it is fast and a dirty tree is the most common stop, so
        // never pay for an Xcode package resolve before learning that.
        try PlanScaffoldInputs.validateOutputDirectory(outputDirectory)
        let git = GitFacts(runner: runner, directory: projectDirectory)
        try await git.rejectOutputInsideRepository(outputDirectory)
        let commit = try await git.cleanHeadCommit()
        let repository = try await RepositoryObservation.read(runner: runner, directory: projectDirectory)
        if let predecessor, predecessor.repository != repository {
            throw OpsError(code: .integrityError, message: "The sealed predecessor repository differs from the current checkout origin.")
        }

        var sourceIdentity = observedIdentity
        let inputs = try await PlanScaffoldInputs(
            app: app,
            scheme: scheme,
            configuration: configuration,
            projectDirectory: projectDirectory,
            outputDirectory: outputDirectory,
            productName: productName,
            teamID: teamID,
            marketingVersion: marketingVersion,
            bundleIdentifier: bundleIdentifier,
            betaReview: betaReview,
            whatToTest: whatToTest,
            group: group,
            metadataAuthoring: metadataAuthoring,
            appStoreSubmission: appStoreSubmission,
            exportCompliance: exportCompliance,
            whatsNew: whatsNew,
            probeXcodeIdentity: {
                if let observedIdentity { return observedIdentity }
                let probed = try await XcodeBuildIdentityProbe(
                    runner: runner,
                    projectDirectory: projectDirectory,
                    container: try XcodeBuildAdapterConfiguration.resolveContainer(
                        projectDirectory: projectDirectory,
                        explicitWorkspacePath: workspace, explicitProjectPath: projectPath
                    ),
                    scheme: scheme,
                    configuration: configuration
                ).identity()
                sourceIdentity = probed
                return probed
            }
        )

        let client = try makeClient()
        let facts = try await AppStoreScaffoldFacts.observe(
            client: client, app: inputs.app, marketingVersion: inputs.marketingVersion
        )
        try facts.rejectBundleIdentifierMismatch(expected: inputs.bundleIdentifier)
        let groups = remoteBuild != nil ? [] : try PlanScaffoldSupport.resolveGroups(
            candidates: facts.groupCandidates,
            requested: inputs.group,
            betaReviewSubmitted: inputs.submitsBetaReview
        )
        let review = try facts.reviewAccess(
            submitsBetaReview: inputs.submitsBetaReview,
            authorsAppStoreMetadata: inputs.authoring.authoring == .enabled
        )

        let proposedBuild = try remoteBuild?.build ?? Self.build(facts: facts, inputs: inputs, predecessor: predecessor)
        let build: String
        if requirePersistedSourceBuild, predecessor == nil, remoteBuild == nil {
            if sourceIdentity == nil {
                sourceIdentity = try await XcodeBuildIdentityProbe(runner: runner, projectDirectory: projectDirectory,
                    container: XcodeBuildAdapterConfiguration.resolveContainer(projectDirectory: projectDirectory,
                        explicitWorkspacePath: workspace, explicitProjectPath: projectPath), scheme: scheme, configuration: configuration).identity()
            }
            guard sourceIdentity?.marketingVersion == inputs.marketingVersion else {
                throw OpsError(code: .configurationError, message: "Persist the intended marketing version in the source before preparing a new archive.")
            }
            build = try SourceVersionCheck.require(identity: sourceIdentity, minimum: proposedBuild)
        } else { build = proposedBuild }
        var copyForward: AppStoreCopyForward?
        if let copyForwardFrom {
            guard inputs.authoring.authoring == .enabled else {
                throw OpsError(code: .usageError,
                    message: "--copy-forward-from only applies to an App Store release that authors store copy.")
            }
            guard copyForwardFrom != inputs.marketingVersion else {
                throw OpsError(code: .usageError,
                    message: "--copy-forward-from must name an earlier version, not \(inputs.marketingVersion) itself.")
            }
            copyForward = try await AppStoreCopyForward.read(client: client, appID: inputs.app, version: copyForwardFrom)
        }
        var draft = try inputs.draft(
            repository: repository, sourceCommit: commit, build: build, groups: groups, review: review,
            copyForward: copyForward?.localizations ?? [], copiedSets: copyForward?.sealed
        )
        if remoteBuild != nil {
            var object = try JSONSerialization.jsonObject(with: CanonicalJSON.data(for: draft)) as! [String: Any]
            var store = object["appStore"] as! [String: Any]
            var readiness = store["readiness"] as! [String: Any]
            var gates = readiness["manualGates"] as! [String]
            gates.append(ReleasePlan.AppStoreIntent.ManualGate.remoteBuildProvenanceAccepted.rawValue)
            readiness["manualGates"] = gates.sorted(); store["readiness"] = readiness; object["appStore"] = store
            draft = try ReleasePlanFile.decodeDraft(JSONSerialization.data(withJSONObject: object))
        }
        return PreparedRelease(inputs: inputs, draft: draft,
            copyForwardPreview: copyForward?.preview(stated: inputs.localizations))
    }

    /// The build this plan releases. An App Store release submits a build that
    /// already exists: with a predecessor run it is exactly that run's sealed
    /// build; without one, a train that already holds builds is refused rather
    /// than minting max+1, which would skip the build verified in TestFlight.
    static func build(
        facts: AppStoreScaffoldFacts, inputs: PlanScaffoldInputs,
        predecessor: ResolvedPromotionPredecessor?
    ) throws -> String {
        if let predecessor {
            guard predecessor.appID == inputs.app, predecessor.marketingVersion == inputs.marketingVersion else {
                throw OpsError(code: .configurationError, message: """
                    Predecessor run released \(predecessor.appID) \(predecessor.marketingVersion); this release is \
                    \(inputs.app) \(inputs.marketingVersion).
                    """)
            }
            guard facts.trainBuilds.contains(predecessor.build) else {
                throw OpsError(code: .remoteStateError, message: """
                    App Store Connect does not list build \(predecessor.build) in the \(inputs.marketingVersion) train \
                    that the predecessor run sealed.
                    """)
            }
            return predecessor.build
        }
        if inputs.authoring.submission == .submit, !facts.trainBuilds.isEmpty {
            throw OpsError(code: .configurationError, message: """
                The \(inputs.marketingVersion) train already holds build(s) \
                \(facts.trainBuilds.sorted { (Int($0) ?? 0) < (Int($1) ?? 0) }.joined(separator: ", ")). An App Store \
                release submits the build TestFlight verified: pass that run's --predecessor-plan and \
                --predecessor-journal instead of archiving build \(facts.nextBuild).
                """)
        }
        return facts.nextBuild
    }
}

struct PreparedRelease {
    let inputs: PlanScaffoldInputs
    let draft: ReleasePlanDraft
    /// Printed by prepare only; what was copied is sealed in the plan.
    var copyForwardPreview: JSONValue? = nil

    func writeFiles() throws {
        let directory = ReleaseRecordArchive.resolvedLocation(inputs.outputDirectory)
        try ReleaseRecordArchive.directory(directory)
        let draftPath = directory + "/" + PlanScaffoldInputs.draftName
        let optionsPath = directory + "/" + PlanScaffoldInputs.exportOptionsName
        let draftBytes = try CanonicalJSON.data(for: draft)
        let options = inputs.exportOptionsBytes
        var info = stat()
        guard lstat(draftPath, &info) != 0, errno == ENOENT else {
            throw OpsError(code: .configurationError, message: "Draft path is occupied. Choose a new private output directory.")
        }
        do {
            // Publish the draft last. A retry can use identical private options left by an interrupted prepare.
            if try !SecureLocalFile.publishPrivate(options, at: optionsPath, replacingExisting: false) {
                let existing = try SecureLocalFile.readBoundedRegularFile(at: optionsPath, maximumBytes: options.count,
                    requiresPrivateOwnership: true, subject: "Existing export options")
                guard existing == options else {
                    throw OpsError(code: .configurationError, message: "Export options differ. Choose a new private output directory.")
                }
            }
            guard try SecureLocalFile.publishPrivate(draftBytes, at: draftPath, replacingExisting: false) else {
                throw OpsError(code: .configurationError, message: "Draft path is occupied. Choose a new private output directory.")
            }
        } catch let error as SecureLocalFile.Error {
            throw OpsError(code: .configurationError, message: error.message)
        }
    }
}
