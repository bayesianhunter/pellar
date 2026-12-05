import Foundation
import PellarASC
import PellarCore

public struct RemoteBuildAdoptionAdapter: ReleaseExecutionAdapter, Sendable {
    public let supportedKinds: Set<ReleasePlan.StepKind> = [.adoptRemoteBuild]
    private let client: any RemoteBuildIdentityClient
    public init(client: any RemoteBuildIdentityClient) { self.client = client }
    public func replaySafety(for step: ReleasePlan.ReleaseStep) -> ReleaseReplaySafety { .safeToRepeat }
    public func observe(plan: ReleasePlan, step: ReleasePlan.ReleaseStep, artifactFingerprint: ReleaseArtifactFingerprint?) async throws -> ReleaseStepObservation {
        guard let selected = plan.remoteBuild else { return .init(state: .unknown, confidence: .unknown, message: "No exact remote build selection is sealed.", recoverySuggestion: "Prepare the plan with --existing-build <exact ASC build ID>; this step cannot choose a build.") }
        do {
            let live = try await RemoteBuildIdentity.observe(id: selected.buildID, appID: plan.app.id,
                bundleIdentifier: plan.app.bundleIdentifier, marketingVersion: plan.release.marketingVersion,
                platform: plan.appStore.platform.rawValue, client: client)
            guard live == selected else { return .init(state: .unknown, confidence: .unknown, message: "Selected remote build identity changed; no adoption or write occurred.", recoverySuggestion: "Read the selected ASC build; if it changed, prepare a new plan for the build that should ship.") }
            return .init(state: .satisfied, confidence: .definitive, evidence: selected.evidence,
                         message: "Exact ASC build selected; local source, artifact and historical TestFlight provenance are not claimed.")
        } catch {
            return .init(state: .unknown, confidence: .unknown, message: "Remote build identity or eligibility could not be re-established.", recoverySuggestion: "Reconcile after resolving the exact ASC build; no build or upload is permitted by this plan.")
        }
    }
    public func apply(plan: ReleasePlan, step: ReleasePlan.ReleaseStep, attemptID: String, artifactFingerprint: ReleaseArtifactFingerprint?) async throws -> ReleaseStepApplication {
        .init(state: .unknown, evidence: [:], message: "Remote build adoption is observe-only.", recoverySuggestion: "Reconcile; this step only re-reads the selected ASC build and never writes.")
    }
}
