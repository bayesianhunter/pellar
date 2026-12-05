import PellarCore
import PellarExecution
import Foundation

/// A reviewable conversation scope, not an authorizer. Exact step grants still
/// come from the current template and pass the existing execution boundary.
enum TestFlightDeliveryPreview {
    static func make(
        plan: ReleasePlan, journal: ReleaseJournal, authorizations: [JSONValue]
    ) throws -> [String: JSONValue] {
        let allowedActions: Set<String> = [
            "archive", "export", "upload", "sync_beta_review_metadata",
            "submit_beta_review", "assign_beta_groups",
        ]
        let actions = authorizations.compactMap { value -> String? in
            guard case .object(let entry) = value, case .string(let action)? = entry["action"] else {
                return nil
            }
            return action
        }
        guard plan.appStore.submission == .none,
              !plan.testFlight.groups.isEmpty,
              actions.allSatisfy({ allowedActions.contains($0) }),
              actions.count == authorizations.count else {
            return [
                "available": .bool(false),
                "acceptedAsAuthorization": .bool(false),
                "reason": .string("A delivery confirmation requires a TestFlight-only plan with exact target groups and no App Store actions."),
            ]
        }

        let scope: [String: JSONValue] = [
            "planHash": .string(plan.planHash),
            "runID": .string(journal.runID),
            "app": .object(try CanonicalJSON.object(from: plan.app)),
            "release": .object(try CanonicalJSON.object(from: plan.release)),
            "sourceCommit": .string(plan.source.commit),
            // Includes verbatim localized What to Test, review contact/notes,
            // non-secret demo identity/locator, and exact group audiences.
            "testFlight": .object(try CanonicalJSON.object(from: plan.testFlight)),
            "actions": .array(actions.map(JSONValue.string)),
        ]
        let provisioningUpdates: JSONValue = actions.contains("archive") || actions.contains("export")
            ? .string(XcodeBuildExecutionAdapter.provisioningUpdatesDisclosure)
            : .null
        return [
            "available": .bool(true),
            "provisioningUpdates": provisioningUpdates,
            "acceptedAsAuthorization": .bool(false),
            "confirmationMode": .string("one_confirmation_for_this_testflight_run"),
            "scope": .object(scope),
            "scopeSHA256": .string(try CanonicalJSON.sha256(of: scope)),
            "endCondition": .string("planned_testflight_groups_available"),
            "requiredLiveReads": .array([.string("Resolve sealed group IDs to current names with asc beta-groups before displaying the confirmation; names never replace bound IDs.")]),
            "instructions": .array([
                "Show exact localized What to Test once together with app/version/build/source, target group names and IDs, planned Beta metadata/review/distribution effects, any provisioningUpdates and an explicit consent expiry.",
                "Obtain one direct reply immediately after that complete preview. Retain the confirmed scope, original prompt, approval time and expiry privately alongside this plan and journal.",
                "For each later needed step, reconcile and bind only its current template values proven by this run's sealed evidence. Reuse the original prompt and authorizedAt, never extend the approved expiry or invent another user reply.",
                "Keep distinct per-step grants and journal events. No App Store metadata, submission or customer release is included.",
                "Wait when Apple requires review; observe already-approved state without another POST. Later builds of a version may still require review.",
                "Stop on changed scope/copy/plan/run, unknown identity or side effect, rejection, revoked consent or expiry. Routine processing and review waits do not require another confirmation.",
            ].map(JSONValue.string)),
        ]
    }
}
