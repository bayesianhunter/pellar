import Foundation
import PellarASC
import PellarCore

public enum PPOIconWorkflow {
    public static func requireDraft(_ experiment: ASCAssetLibraryResource, appID: String, experimentID: String) throws {
        guard experiment.type == "appStoreVersionExperiments", experiment.id == experimentID,
              experiment.relationshipID("app") == appID, experiment.attribute("platform") == "IOS",
              experiment.attribute("state") == "PREPARE_FOR_SUBMISSION",
              experiment.attribute("startDate") == nil, experiment.attribute("endDate") == nil else {
            throw OpsError(code: .interactionRequired, message: "App icon authoring requires the exact app's never-started iOS draft experiment.")
        }
    }

    public static func binaryCheck(client: ASCClient, appID: String, experimentID: String, name: String) async throws -> [String: JSONValue] {
        var facts: [String: JSONValue] = ["status": "notValidated", "scope": "published_binary_contains_alternate_icon",
                                         "customerVisibility": "not_verified"]
        var provenNames: Set<String>?
        do {
            let experiment = try await client.ppoIconExperiment(id: experimentID)
            guard experiment.id == experimentID, experiment.type == "appStoreVersionExperiments", experiment.relationshipID("app") == appID,
                  let versionID = experiment.relationshipID("latestControlVersion") else { return facts }
            let version = try await client.assetLibraryVersion(id: versionID)
            guard version.id == versionID, version.type == "appStoreVersions", version.relationshipID("app") == appID,
                  ["READY_FOR_DISTRIBUTION", "READY_FOR_SALE"].contains(version.attribute("appVersionState") ?? version.attribute("appStoreState") ?? "") else { return facts }
            let build = try await client.ppoIconBuild(versionID: versionID)
            guard build.type == "builds", build.relationshipID("app") == appID,
                  build.attribute("processingState") == "VALID" else { return facts }
            facts["versionID"] = .string(versionID); facts["buildID"] = .string(build.id)
            var names = Set<String>(), seen = Set<String>(), cursors = Set<String>(), cursor: String?
            repeat {
                let page = try await client.ppoIconBuildIcons(buildID: build.id, cursor: cursor)
                for icon in page.items {
                    guard icon.type == "buildIcons", seen.insert(icon.id).inserted, seen.count <= 1000 else { return facts }
                    if icon.attribute("iconType") == "ALTERNATE_EXPERIMENT" {
                        guard let value = icon.attribute("name"), !value.isEmpty else { return facts }
                        names.insert(value)
                    }
                }
                guard page.pagination.hasMore else { break }
                guard let next = page.pagination.nextCursor, cursors.insert(next).inserted else { return facts }
                cursor = next
            } while true
            // An empty rendered-icon response does not establish an exhaustive
            // alternate-icon manifest for the published binary.
            if !names.isEmpty { provenNames = names }
        } catch {
            if mustStopBeforeWrite(error) { throw error }
            facts["probeErrorCode"] = .string((error as? OpsError)?.code.rawValue ?? "unavailable")
        }
        if let names = provenNames {
            guard names.contains(name) else {
                throw OpsError(code: .interactionRequired, message: "The selected icon is absent from the published build's observed alternate experiment icon list.",
                               details: ["remoteWrites": false, "versionID": facts["versionID"] ?? .null, "buildID": facts["buildID"] ?? .null])
            }
            facts["status"] = "observed_in_published_build"
        }
        return facts
    }

    /// The probe is best-effort, but cancellation or a refused credential must stop the write.
    private static func mustStopBeforeWrite(_ error: any Error) -> Bool {
        if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled { return true }
        guard let error = error as? OpsError else { return false }
        // The URLSession transport wraps a cancelled request as a transport error.
        return [.authenticationError, .authorizationError].contains(error.code)
            || error.details?["urlErrorCode"] == .int(URLError.cancelled.rawValue)
    }
}
