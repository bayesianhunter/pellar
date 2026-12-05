import PellarCore
import Foundation
import Testing

@testable import PellarCLI

/// An App Store kind missing from the allow-list passes `plan create` and
/// `plan validate` and fails only at `reconcile`, so every one must be listed.
@Suite("promotion reachable step kinds")
struct PromotionReachableKindsTests {
    @Test("explicit remote build selection reaches the promotion composition without build adapters")
    func remoteBuildAdoptionIsReachable() {
        #expect(ReleaseRunLoaded.promotionReachableKinds.contains(.adoptRemoteBuild))
        #expect(!ReleaseRunLoaded.promotionForbiddenKinds.contains(.adoptRemoteBuild))
    }
    /// Derived from the enum so a new step kind is covered without a second list.
    private var appStoreKinds: Set<ReleasePlan.StepKind> {
        Set(
            ReleasePlan.StepKind.allCases.filter {
                $0.rawValue.contains("app_store")
                    // Not named for App Store but only ever composed by an
                    // App Store authoring plan.
                    || $0 == .setExportCompliance
                    || $0 == .cancelBlockingReviewSubmission
                    || $0 == .configurePhasedRelease
            }
        )
    }

    @Test("every App Store step kind is reachable in a promotion")
    func appStoreKindsAreReachable() {
        let unreachable = appStoreKinds.intersection(
            ReleaseRunLoaded.promotionForbiddenKinds
        )
        #expect(
            unreachable.isEmpty,
            """
            These App Store step kinds are composed into plans but forbidden in a \
            promotion, so a promotion carrying them fails at reconcile: \
            \(unreachable.map(\.rawValue).sorted().joined(separator: ", ")). \
            Add them to promotionReachableKinds.
            """
        )
    }

    /// Widening the allow-list must never let a promotion produce a new binary.
    @Test("build and upload kinds stay forbidden in a promotion")
    func buildAndUploadKindsStayForbidden() {
        let mustStayForbidden: Set<ReleasePlan.StepKind> = [
            .archive, .export, .validateArtifact, .upload, .waitForBuildProcessing,
        ]
        #expect(mustStayForbidden.isSubset(of: ReleaseRunLoaded.promotionForbiddenKinds))
    }
}
