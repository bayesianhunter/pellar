import PellarASC
import PellarCLI
import PellarCore
import CoreGraphics
import CryptoKit
import Darwin
import Foundation
import ImageIO
import Testing

private final class AssetCommandWire: ASCTransporting, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [ASCRequest] = []
    var requests: [ASCRequest] { lock.withLock { storage } }
    func send(_ request: ASCRequest) async throws -> ASCResponse {
        lock.withLock { storage.append(request) }
        throw OpsError(code: .internalError, message: "Offline material command unexpectedly contacted ASC.")
    }
}
private struct AssetCommandResult {
    let exitCode: Int32
    let stdout: [String]
    let stderr: [String]
    func envelope() throws -> Envelope { try JSONDecoder().decode(Envelope.self, from: Data(stdout.joined().utf8)) }
    func data() throws -> [String: JSONValue] {
        guard case .object(let value)? = try envelope().data else { throw NSError(domain: "asset-command-fixture", code: 1) }
        return value
    }
}
private func runAssetCommand(_ arguments: [String],
    wire: AssetCommandWire? = nil) async -> AssetCommandResult {
    let out = OutputLines(), err = OutputLines()
    let managedRoot = "/private/tmp/pellar-asset-cli-" + UUID().uuidString.lowercased()
    defer { try? FileManager.default.removeItem(atPath: managedRoot) }
    // Empty environment plus nil transport means local commands have no
    // credential source. Any accidental credential resolution fails locally.
    let exit = await ASCOverrides.$environment.withValue(["PELLAR_RECORDS_DIRECTORY": managedRoot]) {
        await ASCOverrides.$transport.withValue(wire) {
            await CLIRunner.run(root: PellarCommand.self,
                toolName: "pellar",
                arguments: arguments + ["--json", "--non-interactive"],
                channels: .init(out: { out.append($0) }, err: { err.append($0) }))
        }
    }
    return .init(exitCode: exit, stdout: out.lines, stderr: err.lines)
}
private enum AssetCommandFixture {
    static func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("asset-command-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return url
    }
    // This complete refData uses a tiny synthetic image, not a device's
    // screenshot dimensions. CLI must use its contents rather than a preset.
    static func reference() throws -> AssetLibraryReference {
        let attributes = #"{"features":[{"featureId":"APP_STORE_VERSIONS","placementPolicies":[{"placementType":"APP_SCREENSHOT","groupLimits":[{"groupIds":["synthetic-group"],"maxCount":10}]}]}],"placementProfileGroups":[{"placementProfileGroupId":"synthetic-group","platform":"IOS","displayClassId":"DEFAULT"}],"displayClasses":[{"displayClassId":"DEFAULT","deviceFamily":"IPHONE","screenDimensions":["2x3"]}],"placementTypes":[{"placementTypeId":"APP_SCREENSHOT","acceptsAssetCategories":["APP_SCREENSHOTS_AND_PREVIEWS"],"specMappings":[{"placementGroupId":"synthetic-group","specs":["synthetic-png"]}]}],"imageSpecs":[{"specId":"synthetic-png","dimensions":{"minWidth":2,"maxWidth":2,"minHeight":3,"maxHeight":3},"aspectRatio":"2:3","compatiblePlacementTypes":["APP_SCREENSHOT"],"alphaAllowed":false,"fileExtensions":[".png"],"mimeTypes":["image/png"],"maxFileSize":100000,"universalAsset":false}],"videoSpecs":[]}"#
        return .init(id: "synthetic-reference", attributes: try JSONDecoder().decode([String: JSONValue].self, from: Data(attributes.utf8)))
    }
    static func image(_ directory: URL, width: Int = 2, height: Int = 3, alpha: Bool = false, green: CGFloat = 0.25) throws -> URL {
        let url = directory.appendingPathComponent("synthetic-\(width)x\(height)-\(alpha).png")
        let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: (alpha ? CGImageAlphaInfo.premultipliedLast : .noneSkipLast).rawValue))
        context.setFillColor(CGColor(red: 1, green: green, blue: 0.5, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try #require(context.makeImage())
        let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        #expect(CGImageDestinationFinalize(destination))
        return url
    }
    static func mixedReference(ambiguous: Bool = false, unmapped: Bool = false) throws -> AssetLibraryReference {
        var attributes = try reference().attributes
        let original = try #require(AssetLibraryReference.objects(attributes["imageSpecs"]).first)
        var specs: [[String: JSONValue]] = []
        for (index, size) in [(2, 3), (3, 2), (4, 5), (5, 4)].enumerated() {
            var spec = original
            spec["specId"] = .string("dynamic-\(index)")
            spec["dimensions"] = .object(["minWidth": .int(size.0), "maxWidth": .int(size.0),
                "minHeight": .int(size.1), "maxHeight": .int(size.1)])
            specs.append(spec)
        }
        if ambiguous {
            var duplicate = specs[0]; duplicate["specId"] = "dynamic-overlap"; specs.append(duplicate)
        }
        attributes["imageSpecs"] = .array(specs.map(JSONValue.object))
        var type = try #require(AssetLibraryReference.objects(attributes["placementTypes"]).first)
        type["specMappings"] = .array([.object(["placementGroupId": "synthetic-group",
            "specs": .array(specs.compactMap { unmapped && $0["specId"] == "dynamic-1" ? nil : $0["specId"] })])])
        attributes["placementTypes"] = .array([.object(type)])
        attributes["placementProfileGroups"] = .array([.object(["placementProfileGroupId": "synthetic-group",
            "platform": "IPHONE_APP_STORE", "displayClassId": "IPHONE_DUO"])])
        attributes["displayClasses"] = .array([.object(["displayClassId": "IPHONE_DUO", "deviceFamily": "IPHONE"])])
        return .init(id: "synthetic-reference", attributes: attributes)
    }
    static func mixedArguments(reference: URL, images: [URL]) -> [String] {
        ["asset-library", "prepare", "--reference", reference.path, "--placement-type", "APP_SCREENSHOT",
            "--placement-group", "synthetic-group", "--display-class", "IPHONE_DUO", "--platform", "IPHONE_APP_STORE"]
            + images.flatMap { ["--file", $0.path] }
    }
    static func draft(_ directory: URL, uploadOnly: Bool = false) throws -> AssetLibraryPlan.Draft {
        let file = try image(directory), bytes = try Data(contentsOf: file)
        let selection = AssetLibraryPlan.Selection(feature: "APP_STORE_VERSIONS", placementType: "APP_SCREENSHOT",
            placementGroup: "synthetic-group", displayClass: "DEFAULT", platform: "IOS")
        let media = AssetLibraryPlan.File(id: "synthetic-file", path: file.path, fileName: file.lastPathComponent,
            sha256: SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined(), fileSize: bytes.count,
            mediaType: "IMAGE", category: "APP_SCREENSHOTS_AND_PREVIEWS", specID: "synthetic-png",
            metadata: .init(width: 2, height: 3, mimeType: "image/png", alpha: false), selection: selection)
        return .init(createdAt: "2026-10-07T00:00:00Z", appID: "synthetic-app", libraryID: "synthetic-library",
            reference: try reference(), files: [media], targets: uploadOnly ? [] : [.init(id: "synthetic-target",
                localizationID: "synthetic-localization", locale: "en-US", placementType: "APP_SCREENSHOT",
                placementGroup: "synthetic-group", displayClass: "DEFAULT", platform: "IOS", order: [.init(fileID: media.id)])])
    }
    static func plan(_ directory: URL, uploadOnly: Bool = false) throws -> (AssetLibraryPlan, URL) {
        let plan = try AssetLibraryPlan.create(draft(directory, uploadOnly: uploadOnly)), url = directory.appendingPathComponent("plan.json")
        try AssetLibraryFiles.write(plan, to: url)
        return (plan, url)
    }
    static func prepareArguments(reference: URL, image: URL) -> [String] {
        ["asset-library", "prepare", "--reference", reference.path, "--placement-type", "APP_SCREENSHOT",
            "--placement-group", "synthetic-group", "--display-class", "DEFAULT", "--platform", "IOS",
            "--spec-id", "synthetic-png", "--file", image.path]
    }
    static func grant(_ plan: AssetLibraryPlan, runID: String, action: AssetLibraryAction = .uploadMedia,
        endOffset: TimeInterval = 3600) throws -> AssetLibraryAuthorization {
        let now = Date(), formatter = ISO8601DateFormatter()
        return .init(planHash: plan.planHash, runID: runID, entries: [.init(authorizationID: "offline-confirmation",
            action: action, confirmationText: "批准这个测试计划的上传素材动作；其他动作需单独确认。",
            authorizedAt: formatter.string(from: now.addingTimeInterval(-60)), expiresAt: formatter.string(from: now.addingTimeInterval(endOffset)),
            scopeSHA256: try AssetLibraryAuthorization.scope(plan: plan, action: action))])
    }
    static func paths(_ value: JSONValue?) -> [String] {
        guard case .array(let values)? = value else { return [] }
        return values.compactMap { item in
            guard case .object(let row) = item, case .string(let path)? = row["path"] else { return nil }
            return path
        }
    }
}

@Suite("Asset Library offline CLI, discovery and material-only authorization")
struct AssetLibraryCommandTests {
    /// One library asset prepared for en-US and for zh-Hans appears twice in
    /// the merged draft. Identical identities merge; conflicting ones do not.
    @Test("creative prepare seals independent slots without an ordering effect or credentials")
    func independentCreativePreparation() async throws {
        let root = try AssetCommandFixture.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let original = try CanonicalJSON.string(for: AssetCommandFixture.reference())
        let data = Data(original.replacingOccurrences(of: "APP_SCREENSHOTS_AND_PREVIEWS", with: "CREATIVE_ASSETS")
            .replacingOccurrences(of: "APP_SCREENSHOT", with: "PRODUCT_PAGE_HEADER_ASSET")
            .replacingOccurrences(of: "\"maxCount\":10", with: "\"maxCount\":1").utf8)
        let snapshot = try JSONDecoder().decode(AssetLibraryReference.self, from: data)
        let reference = root.appendingPathComponent("reference.json"), assetPath = root.appendingPathComponent("asset.json"), output = root.appendingPathComponent("prepared.json")
        try AssetLibraryFiles.write(snapshot, to: reference)
        let asset = AssetLibraryPlan.LibraryAsset(id: "creative-image", mediaType: "IMAGE", fileName: "creative.png", fileSize: 1234, category: "CREATIVE_ASSETS", specID: "synthetic-png")
        try AssetLibraryFiles.write(asset, to: assetPath)
        let result = await runAssetCommand(["asset-library", "prepare", "--reference", reference.path,
            "--placement-type", "PRODUCT_PAGE_HEADER_ASSET", "--placement-group", "synthetic-group", "--display-class", "DEFAULT", "--platform", "IOS",
            "--asset", assetPath.path, "--locale", "en-US", "--localization-id", "locale", "--output", output.path])
        #expect(result.exitCode == 0)
        let prepared = try AssetLibraryFiles.readPrepared(output)
        #expect(prepared.target.orderingPolicy == .independentSlots)
        let plan = try AssetLibraryPlan.create(.init(createdAt: "2026-11-08T00:00:00Z", appID: "app", libraryID: "library", reference: snapshot,
            files: [], targets: [prepared.target], assets: prepared.assets))
        #expect(plan.effects.map(\.action) == [.createPlacements])
    }
    @Test("Header and Search prepared separately for one page seal as one target; other repeated groups are refused")
    func preparedCreativeSlotsMerge() throws {
        let header = "PRODUCT_PAGE_HEADER_ASSET", search = "APP_STORE_SEARCH_RESULTS_ASSET"
        let kept = AssetLibraryPlan.ExistingPlacement(id: "kept", assetID: "kept-asset", mediaType: "IMAGE", placementType: "OTHER")
        func part(_ type: String, _ member: AssetLibraryPlan.Member, group: String = "creative", baseline: [AssetLibraryPlan.ExistingPlacement] = [],
            policy: AssetLibraryPlan.OrderingPolicy? = .independentSlots) -> AssetLibraryPrepared {
            .init(files: [], target: .init(id: "target-\(group)", localizationID: "page", locale: "zh-Hans", feature: "CUSTOM_PRODUCT_PAGES",
                placementType: type, placementGroup: group, displayClass: "DEFAULT", platform: "ANY", baseline: baseline,
                order: baseline.map { .init(placementID: $0.id) } + [member], orderingPolicy: policy))
        }
        let files = try AssetLibraryPrepared.mergedTargets([part(header, .init(fileID: "h")), part(search, .init(fileID: "s"))])
        #expect(files.count == 1 && files[0].order == [.init(fileID: "h"), .init(fileID: "s")] && files[0].orderingPolicy == .independentSlots)
        // A baseline member is kept once, and the side reusing an asset leads.
        let mixed = try AssetLibraryPrepared.mergedTargets([part(header, .init(fileID: "h"), baseline: [kept]), part(search, .init(assetID: "s"), baseline: [kept])])
        #expect(mixed.map(\.placementType) == [search])
        #expect(mixed[0].order == [.init(placementID: "kept"), .init(assetID: "s"), .init(fileID: "h")])
        #expect(try AssetLibraryPrepared.mergedTargets([part(header, .init(fileID: "h")), part(search, .init(fileID: "s"), group: "other")]).count == 2)
        for refused in [
            [part(header, .init(fileID: "a")), part(header, .init(fileID: "b"))],
            [part(header, .init(fileID: "h"), policy: nil), part(search, .init(fileID: "s"), policy: nil)],
            [part(header, .init(fileID: "h")), part(search, .init(fileID: "s"), baseline: [kept])],
            [part(header, .init(assetID: "h")), part(search, .init(assetID: "s"))],
        ] { #expect(throws: OpsError.self) { try AssetLibraryPrepared.mergedTargets(refused) } }
    }
    @Test("separately prepared Header and Search files or assets seal through plan create", arguments: ["files", "mixed", "assets"])
    func preparedCreativeSlotsSeal(source: String) async throws {
        let root = try AssetCommandFixture.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let types = ["PRODUCT_PAGE_HEADER_ASSET", "APP_STORE_SEARCH_RESULTS_ASSET"]
        let base = try CanonicalJSON.string(for: AssetCommandFixture.reference())
            .replacingOccurrences(of: "APP_SCREENSHOTS_AND_PREVIEWS", with: "CREATIVE_ASSETS").replacingOccurrences(of: "\"maxCount\":10", with: "\"maxCount\":1")
        let each = try types.map { try JSONDecoder().decode(AssetLibraryReference.self, from: Data(base.replacingOccurrences(of: "APP_SCREENSHOT", with: $0).utf8)).attributes }
        var attributes = each[0]
        attributes["placementTypes"] = .array(each.flatMap { AssetLibraryReference.objects($0["placementTypes"]).map(JSONValue.object) })
        attributes["imageSpecs"] = .array(AssetLibraryReference.objects(each[0]["imageSpecs"]).map { spec in
            .object(spec.merging(["compatiblePlacementTypes": .array(types.map(JSONValue.string))]) { $1 }) })
        var feature = try #require(AssetLibraryReference.objects(attributes["features"]).first)
        feature["placementPolicies"] = .array(each.flatMap { AssetLibraryReference.objects($0["features"]).flatMap { AssetLibraryReference.objects($0["placementPolicies"]).map(JSONValue.object) } })
        attributes["features"] = .array([.object(feature)])
        let reference = root.appendingPathComponent("reference.json")
        try AssetLibraryFiles.write(AssetLibraryReference(id: "synthetic-reference", attributes: attributes), to: reference)

        func prepare(_ index: Int, reuse: Bool, baseline: URL? = nil) async throws -> String {
            let output = root.appendingPathComponent("prepared-\(index)-\(reuse)-\(baseline != nil).json"), member: [String]
            if reuse {
                let path = root.appendingPathComponent("asset-\(index).json")
                if !FileManager.default.fileExists(atPath: path.path) {
                    try AssetLibraryFiles.write(AssetLibraryPlan.LibraryAsset(id: "asset-\(index)", mediaType: "IMAGE", fileName: "\(index).png",
                        fileSize: 1_234, category: "CREATIVE_ASSETS", specID: "synthetic-png"), to: path)
                }
                member = ["--asset", path.path]
            } else {
                // Distinct bytes per slot: file IDs are content hashes.
                let folder = root.appendingPathComponent("slot-\(index)")
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                member = ["--file", try AssetCommandFixture.image(folder, green: CGFloat(index)).path, "--category", "CREATIVE_ASSETS"]
            }
            let result = await runAssetCommand(["asset-library", "prepare", "--reference", reference.path, "--placement-type", types[index],
                "--placement-group", "synthetic-group", "--display-class", "DEFAULT", "--platform", "IOS", "--locale", "en-US", "--localization-id", "locale",
                "--output", output.path] + member + (baseline.map { ["--baseline", $0.path] } ?? []))
            #expect(result.exitCode == 0, "\(result)")
            return output.path
        }
        func create(_ parts: [String], _ name: String) async throws -> AssetLibraryPlan? {
            let url = root.appendingPathComponent(name)
            let result = await runAssetCommand(["asset-library", "plan", "create"] + parts.flatMap { ["--prepared", $0] }
                + ["--reference", reference.path, "--app", "synthetic-app", "--library-id", "synthetic-library", "--output", url.path])
            return result.exitCode == 0 ? try AssetLibraryFiles.readPlan(url) : nil
        }
        let header = try await prepare(0, reuse: source == "assets"), search = try await prepare(1, reuse: source != "files")
        let combined = try await create([header, search], "plan.json")
        if source == "assets" {
            // Refused with the two-plan route, which must itself work.
            #expect(combined == nil)
            #expect(try await create([header], "first.json")?.effects.map(\.action) == [.createPlacements])
            let baseline = root.appendingPathComponent("baseline.json")
            try AssetLibraryFiles.write([AssetLibraryPlan.ExistingPlacement(id: "placed-header", assetID: "asset-0", mediaType: "IMAGE", placementType: types[0])], to: baseline)
            let second = try #require(try await create([try await prepare(1, reuse: true, baseline: baseline)], "second.json"))
            #expect(second.effects.map(\.action) == [.createPlacements])
            #expect(second.draft.targets[0].order == [.init(placementID: "placed-header"), .init(assetID: "asset-1")])
        } else {
            let plan = try #require(combined)
            #expect(plan.draft.targets.count == 1 && plan.draft.targets[0].order.count == 2)
            #expect(plan.effects.filter { $0.action == .createPlacements }.count == 2)
            #expect(!plan.effects.contains { $0.action == .orderPlacements })
            #expect(Set(plan.effects.compactMap { plan.placementSource($0)?.placementType }) == Set(types))
        }
    }
    @Test("prepared targets that reuse one library asset seal into one plan")
    func preparedTargetsShareAnAsset() async throws {
        let directory = try AssetCommandFixture.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let reference = directory.appendingPathComponent("reference.json")
        try AssetLibraryFiles.write(AssetCommandFixture.reference(), to: reference)
        func asset(size: Int = 1_234) -> AssetLibraryPlan.LibraryAsset {
            .init(id: "asset-shared", mediaType: "IMAGE", fileName: "shared.png", fileSize: size,
                category: "APP_SCREENSHOTS_AND_PREVIEWS", specID: "synthetic-png")
        }
        func prepared(_ locale: String, _ asset: AssetLibraryPlan.LibraryAsset) throws -> String {
            let url = directory.appendingPathComponent("prepared-\(locale)-\(asset.fileSize).json")
            try AssetLibraryFiles.write(AssetLibraryPrepared(files: [], target: .init(
                id: "target-\(locale)", localizationID: "localization-\(locale)", locale: locale,
                placementType: "APP_SCREENSHOT", placementGroup: "synthetic-group", displayClass: "DEFAULT",
                platform: "IOS", order: [.init(assetID: asset.id)]), assets: [asset]), to: url)
            return url.path
        }
        func create(_ parts: [String], _ name: String) async -> AssetCommandResult {
            await runAssetCommand(["asset-library", "plan", "create"] + parts.flatMap { ["--prepared", $0] }
                + ["--reference", reference.path, "--app", "synthetic-app", "--library-id", "synthetic-library",
                   "--output", directory.appendingPathComponent(name).path])
        }
        let english = try prepared("en-US", asset()), chinese = try prepared("zh-Hans", asset())
        let created = await create([english, chinese], "plan.json")
        #expect(created.exitCode == 0)
        let plan = try AssetLibraryFiles.readPlan(directory.appendingPathComponent("plan.json"))
        #expect(plan.draft.assets == [asset()])
        #expect(plan.draft.targets.map(\.locale) == ["en-US", "zh-Hans"])
        #expect(plan.effects.filter { $0.action == .createPlacements }.count == 2)
        #expect(!plan.effects.contains { $0.action == .uploadMedia })

        // Same ID, different identity: refused, nothing sealed.
        let conflicting = await create([english, try prepared("zh-Hans", asset(size: 9_999))], "conflict.json")
        #expect(conflicting.exitCode != 0)
        #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("conflict.json").path))
    }

    @Test("closed no-write attempts expose a fresh confirmation template while legacy unknown0 remains observe-only", arguments: ["closed", "unknownZero", "rateLimited"])
    func noWriteRecoveryDiscovery(state: String) async throws {
        let directory = try AssetCommandFixture.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let (plan, path) = try AssetCommandFixture.plan(directory, uploadOnly: true)
        let journalURL = directory.appendingPathComponent("journal.jsonl"), store = AssetLibraryJournalStore(url: journalURL)
        var journal = try store.start(plan: plan, at: Date())
        let grant = try AssetCommandFixture.grant(plan, runID: journal.runID), entry = grant.entries[0]
        let effect = plan.effects[0], attempt = UUID().uuidString.lowercased()
        let grantEvidence: [String: JSONValue] = ["authorization_id": .string(entry.authorizationID),
            "authorization_sha256": .string(try CanonicalJSON.sha256(of: entry))]
        journal = try store.append(plan: plan, expectedHead: journal.head, at: Date(), kind: .intent,
            effectID: effect.id, attemptID: attempt, evidence: grantEvidence)
        let originalBytes = try Data(contentsOf: journalURL)
        var closure = grantEvidence
        closure.merge(["reason": "first_write_gate_rejected", "write_attempt_count": .int(0),
            "first_write_dispatched": false, "gate_error_code": "authorization_error"]) { _, rhs in rhs }
        if state == "rateLimited" {
            closure = grantEvidence.merging(["reason": "first_write_rejected", "write_attempt_count": 1,
                "first_write_dispatched": true, "http_status": 429, "error_code": "rate_limited"]) { _, rhs in rhs }
        }
        journal = try store.append(plan: plan, expectedHead: journal.head, at: Date(),
            kind: state == "unknownZero" ? .unknown : .abortedNoWrite, effectID: effect.id, attemptID: attempt,
            evidence: state == "unknownZero" ? ["write_attempt_count": .int(0)] : closure)
        #expect(try Data(contentsOf: journalURL).starts(with: originalBytes))
        let before = try Data(contentsOf: journalURL), wire = AssetCommandWire()
        let base = ["--plan", path.path, "--journal", journalURL.path]
        let status = await runAssetCommand(["asset-library", "run", "status"] + base, wire: wire)
        let statusData = try status.data()
        #expect(status.exitCode == 0 && statusData["runID"] == .string(journal.runID))
        let template = await runAssetCommand(["asset-library", "plan", "authorization-template"] + base
            + ["--action", AssetLibraryAction.uploadMedia.rawValue], wire: wire)
        if state == "rateLimited" {
            #expect(statusData["status"] == "rate_limited")
            guard case .object(let next)? = statusData["nextAction"], case .array(let cancel)? = next["command"] else {
                Issue.record("Missing blocked action"); return
            }
            #expect(next["kind"] == "blocked" && next["action"] == "inspect_rate_limit")
            #expect(cancel == (["pellar", "asset-library", "run", "cancel"] + base).map(JSONValue.string))
            #expect(template.exitCode == OpsErrorCode.rateLimited.exitCode)
            #expect(try template.envelope().error?.details == .object(["nextAction": .object(next)]))
            #expect(try Data(contentsOf: journalURL) == before)
            let cancelled = await runAssetCommand(argv(cancel), wire: wire)
            #expect(try cancelled.data()["status"] == "cancelled")
            return
        }
        #expect(statusData["status"] == .string(state == "closed" ? "awaiting_authorization" : "unknown"))
        guard case .object(let next)? = statusData["nextAction"], case .array(let command)? = next["command"] else { Issue.record("Missing exact continuation"); return }
        #expect(command.contains(.string(state == "closed" ? "authorization-template" : "reconcile")))
        if state == "closed" {
            let templateData = try template.data()
            #expect(template.exitCode == 0 && templateData["requiresDirectConfirmation"] == true)
            guard case .object(let authorization)? = templateData["authorization"],
                  case .array(let entries)? = authorization["entries"], case .object(let newEntry) = entries[0] else {
                Issue.record("missing new confirmation template"); return
            }
            #expect(newEntry["authorizationID"] != grantEvidence["authorization_id"])
            #expect(newEntry["confirmationText"] == .null && newEntry["authorizedAt"] == .null && newEntry["expiresAt"] == .null)
            #expect(authorization["runID"] == .string(journal.runID) && authorization["schemaVersion"] == "pellar/1.0.0")
        } else {
            #expect(template.exitCode == OpsErrorCode.interactionRequired.exitCode)
            #expect(try template.envelope().error?.code == "interaction_required")
        }
        let fresh = AssetLibraryAuthorization(planHash: plan.planHash, runID: journal.runID, entries: [.init(
            authorizationID: "new-offline-consent", action: entry.action, confirmationText: "New fixture consent.",
            authorizedAt: entry.authorizedAt, expiresAt: entry.expiresAt, scopeSHA256: entry.scopeSHA256)])
        let authorizationURL = directory.appendingPathComponent("new-grant.json")
        try AssetLibraryFiles.write(fresh, to: authorizationURL)
        let validated = await runAssetCommand(["asset-library", "plan", "validate-authorization"] + base
            + ["--authorization", authorizationURL.path], wire: wire)
        #expect(validated.exitCode == (state == "closed" ? 0 : OpsErrorCode.authorizationError.exitCode))
        if state == "closed" {
            let oldURL = directory.appendingPathComponent("old-grant.json"); try AssetLibraryFiles.write(grant, to: oldURL)
            let old = await runAssetCommand(["asset-library", "plan", "validate-authorization"] + base
                + ["--authorization", oldURL.path], wire: wire)
            #expect(old.exitCode == OpsErrorCode.authorizationError.exitCode)
        }
        let after = try Data(contentsOf: journalURL)
        #expect(wire.requests.isEmpty && after == before)
    }

    @Test("plan create/show seals exact local intent without credentials or ASC")
    func createAndShow() async throws {
        let directory = try AssetCommandFixture.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let draft = try AssetCommandFixture.draft(directory), input = directory.appendingPathComponent("draft.json")
        let output = directory.appendingPathComponent("plan.json")
        try AssetLibraryFiles.write(draft, to: input)
        let created = await runAssetCommand(["asset-library", "plan", "create", "--input", input.path, "--output", output.path])
        #expect(created.exitCode == 0 && created.stdout.count == 1 && created.stderr.isEmpty)
        let plan = try AssetLibraryFiles.readPlan(output)
        guard case .object(let artifacts)? = try created.data()["artifacts"] else { Issue.record("Missing material artifacts"); return }
        #expect(artifacts["planHash"] == .string(plan.planHash))
        #expect(plan.draft == draft)
        let wire = AssetCommandWire()
        let shown = await runAssetCommand(["asset-library", "plan", "show", "--plan", output.path], wire: wire)
        #expect(shown.exitCode == 0 && wire.requests.isEmpty)
        #expect(try shown.envelope().command == "pellar asset-library plan show")
        #expect(try shown.data()["requiresDirectConfirmation"] == true)
        #expect(!shown.stdout.joined().contains("production_verified"))
        let original = try Data(contentsOf: output)
        let repeated = await runAssetCommand(["asset-library", "plan", "create", "--input", input.path, "--output", output.path])
        #expect(repeated.exitCode == 0 && repeated.stdout.count == 1)
        #expect(try Data(contentsOf: output) == original)
    }

    @Test("start/status/cancel are local, idempotent and preserve the recorded run")
    func localLifecycle() async throws {
        let directory = try AssetCommandFixture.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let (_, path) = try AssetCommandFixture.plan(directory), journal = directory.appendingPathComponent("nested/journal.jsonl")
        let base = ["--plan", path.path, "--journal", journal.path]
        let started = await runAssetCommand(["asset-library", "run", "start"] + base)
        #expect(started.exitCode == 0)
        let first = try started.data(), before = try Data(contentsOf: journal)
        #expect(first["status"] == "awaiting_authorization")
        #expect(first["reviewApprovalVerified"] == false && first["storeVisibilityVerified"] == false)
        let repeated = await runAssetCommand(["asset-library", "run", "start"] + base)
        let repeatedData = try repeated.data()
        #expect(repeated.exitCode == 0 && repeatedData["runID"] == first["runID"])
        #expect(try Data(contentsOf: journal) == before)
        let status = await runAssetCommand(["asset-library", "run", "status"] + base)
        let statusData = try status.data()
        #expect(status.exitCode == 0 && statusData["status"] == "awaiting_authorization")
        let cancelled = await runAssetCommand(["asset-library", "run", "cancel"] + base)
        let cancelledData = try cancelled.data()
        #expect(cancelled.exitCode == 0 && cancelledData["status"] == "cancelled")
        let cancelledBytes = try Data(contentsOf: journal)
        let again = await runAssetCommand(["asset-library", "run", "cancel"] + base)
        let againData = try again.data()
        #expect(again.exitCode == 0 && againData["runID"] == first["runID"])
        #expect(try Data(contentsOf: journal) == cancelledBytes)
    }

    @Test("status never reconstructs a missing journal or infers material completion")
    func missingJournal() async throws {
        let directory = try AssetCommandFixture.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let (_, path) = try AssetCommandFixture.plan(directory), journal = directory.appendingPathComponent("missing.jsonl")
        let result = await runAssetCommand(["asset-library", "run", "status", "--plan", path.path, "--journal", journal.path])
        #expect(result.exitCode == OpsErrorCode.configurationError.exitCode && result.stdout.count == 1)
        #expect(try result.envelope().error?.code == "configuration_error")
        #expect(!FileManager.default.fileExists(atPath: journal.path))
    }

    @Test("upload-only plans expose one independent upload action and no placement or ordering grant")
    func uploadOnlyTemplate() async throws {
        let directory = try AssetCommandFixture.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let (plan, path) = try AssetCommandFixture.plan(directory, uploadOnly: true), journal = directory.appendingPathComponent("journal.jsonl")
        #expect(plan.effects.count == 1 && plan.effects[0].action == .uploadMedia)
        let base = ["--plan", path.path, "--journal", journal.path]
        #expect((await runAssetCommand(["asset-library", "run", "start"] + base)).exitCode == 0)
        let template = await runAssetCommand(["asset-library", "plan", "authorization-template"] + base + ["--action", "upload_asset_library_media"])
        let templateData = try template.data()
        #expect(template.exitCode == 0 && templateData["requiresDirectConfirmation"] == true)
        guard case .object(let artifact)? = try template.data()["authorization"],
              case .array(let entries)? = artifact["entries"], case .object(let entry) = entries[0]
        else { Issue.record("missing exact upload grant template"); return }
        #expect(entry["confirmationText"] == .null && entry["authorizedAt"] == .null && entry["expiresAt"] == .null)
        #expect(entry["scopeSHA256"] == .string(try AssetLibraryAuthorization.scope(plan: plan, action: .uploadMedia)))
        let next = await runAssetCommand(["asset-library", "plan", "authorization-template"] + base + ["--action", "create_asset_library_placements"])
        let nextEnvelope = try next.envelope()
        #expect(next.exitCode != 0 && nextEnvelope.error?.code == "interaction_required")
    }

    @Test("validate-authorization checks exact plan/run and current expiry without executing the grant", arguments: ["valid", "wrongRun", "expired", "cancelled"])
    func validateGrant(caseName: String) async throws {
        let directory = try AssetCommandFixture.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let (plan, path) = try AssetCommandFixture.plan(directory), journal = directory.appendingPathComponent("journal.jsonl")
        let store = AssetLibraryJournalStore(url: journal)
        var state = try store.start(plan: plan, at: Date())
        let grant = try AssetCommandFixture.grant(plan, runID: caseName == "wrongRun" ? UUID().uuidString.lowercased() : state.runID,
            endOffset: caseName == "expired" ? -1 : 3600)
        if caseName == "cancelled" { state = try store.append(plan: plan, expectedHead: state.head, at: Date(), kind: .cancelled) }
        let grantURL = directory.appendingPathComponent("grant.json")
        try AssetLibraryFiles.write(grant, to: grantURL)
        let before = try Data(contentsOf: journal), wire = AssetCommandWire()
        let result = await runAssetCommand(["asset-library", "plan", "validate-authorization", "--plan", path.path,
            "--journal", journal.path, "--authorization", grantURL.path], wire: wire)
        #expect(wire.requests.isEmpty && result.stdout.count == 1)
        #expect(result.exitCode == 0 ? caseName == "valid" : caseName != "valid")
        #expect(try Data(contentsOf: journal) == before)
        if caseName == "valid" { #expect(try result.data()["valid"] == true) }
        else { #expect(try result.envelope().error?.code == (caseName == "cancelled" ? "interaction_required" : "authorization_error")) }
    }

    @Test("prepare decodes the local synthetic PNG and hashes its bytes without any credentials")
    func prepareWithoutCredentials() async throws {
        let directory = try AssetCommandFixture.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let reference = directory.appendingPathComponent("reference.json"), image = try AssetCommandFixture.image(directory)
        try AssetLibraryFiles.write(AssetCommandFixture.reference(), to: reference)
        let result = await runAssetCommand(AssetCommandFixture.prepareArguments(reference: reference, image: image))
        #expect(result.exitCode == 0 && result.stdout.count == 1 && result.stderr.isEmpty)
        let data = try result.data()
        #expect(data["localPropertiesVerified"] == true)
        #expect(data["ascProcessingVerified"] == false && data["reviewApproved"] == false && data["storeVisibilityVerified"] == false)
        #expect(data["target"] == nil)
        guard case .array(let files)? = data["files"], case .object(let file) = files[0],
              case .object(let metadata)? = file["metadata"] else { Issue.record("missing prepared local file"); return }
        #expect(metadata["width"] == 2 && metadata["height"] == 3 && metadata["alpha"] == false)
        let bytes = try Data(contentsOf: image)
        #expect(file["sha256"] == .string(SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()))
        #expect(file["fileSize"] == .int(bytes.count))
    }

    @Test("mixed Duo sizes prepare into one ordered target and seal a plan without network access")
    func prepareMixedDuo() async throws {
        let directory = try AssetCommandFixture.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let reference = directory.appendingPathComponent("reference.json"), baseline = directory.appendingPathComponent("baseline.json")
        let prepared = directory.appendingPathComponent("prepared.json"), planURL = directory.appendingPathComponent("plan.json")
        try AssetLibraryFiles.write(AssetCommandFixture.mixedReference(), to: reference)
        try AssetLibraryFiles.write([AssetLibraryPlan.ExistingPlacement(id: "old-placement", assetID: "old-asset",
            mediaType: "IMAGE", placementType: "APP_SCREENSHOT")], to: baseline)
        let images = try [(2, 3), (3, 2), (4, 5), (5, 4)].map {
            try AssetCommandFixture.image(directory, width: $0.0, height: $0.1)
        }
        let wire = AssetCommandWire()
        let absentKey = directory.appendingPathComponent("absent-context.p8").path
        let result = await runAssetCommand(AssetCommandFixture.mixedArguments(reference: reference, images: images)
            + ["--locale", "en-US", "--localization-id", "synthetic-localization", "--baseline", baseline.path,
               "--app", "synthetic-app", "--library-id", "synthetic-library", "--profile", "unconfigured-context",
               "--key-kind", "individual", "--key-id", "SYNTHKEY01", "--private-key", absentKey,
               "--output", prepared.path], wire: wire)
        #expect(result.exitCode == 0 && wire.requests.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: absentKey))
        guard case .object(let next)? = try result.data()["nextAction"], case .array(let values)? = next["command"] else {
            Issue.record("Missing exact local plan continuation"); return
        }
        let command = values.compactMap { if case .string(let value) = $0 { value } else { nil } }
        #expect(command.contains("unconfigured-context") && command.contains(absentKey))
        let part = try AssetLibraryFiles.readPrepared(prepared)
        #expect(part.files.map(\.specID) == ["dynamic-0", "dynamic-1", "dynamic-2", "dynamic-3"])
        #expect(part.target.order == [.init(placementID: "old-placement")] + part.files.map { .init(fileID: $0.id) })
        let created = await runAssetCommand(Array(command.dropFirst()) + ["--output", planURL.path], wire: wire)
        #expect(created.exitCode == 0 && wire.requests.isEmpty)
        let plan = try AssetLibraryFiles.readPlan(planURL)
        #expect(plan.draft.targets.count == 1 && plan.draft.files.count == 4)
        #expect(plan.draft.targets[0].order == part.target.order)
    }

    @Test("automatic matching rejects unsupported, ambiguous, unmapped and alpha media; explicit pins remain strict",
        arguments: ["unsupported", "ambiguous", "unmapped", "alpha", "explicitMismatch"])
    func rejectAutomaticSpec(caseName: String) async throws {
        let directory = try AssetCommandFixture.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let reference = directory.appendingPathComponent("reference.json")
        try AssetLibraryFiles.write(AssetCommandFixture.mixedReference(ambiguous: caseName == "ambiguous", unmapped: caseName == "unmapped"), to: reference)
        let size = caseName == "unsupported" ? (9, 9) : ["unmapped", "explicitMismatch"].contains(caseName) ? (3, 2) : (2, 3)
        let image = try AssetCommandFixture.image(directory, width: size.0, height: size.1, alpha: caseName == "alpha")
        let base = AssetCommandFixture.mixedArguments(reference: reference, images: [image])
        let wire = AssetCommandWire()
        let result = await runAssetCommand(base + (caseName == "explicitMismatch" ? ["--spec-id", "dynamic-0"] : []), wire: wire)
        #expect(result.exitCode != 0 && wire.requests.isEmpty)
        if caseName != "explicitMismatch" { #expect(try result.envelope().error?.code == "usage_error") }
        if caseName == "ambiguous" {
            let pinned = await runAssetCommand(base + ["--spec-id", "dynamic-0"], wire: wire)
            #expect(pinned.exitCode == 0 && wire.requests.isEmpty)
        }
    }

    @Test("mixed-size preparation counts all new and existing screenshots against the shared group limit")
    func mixedDuoCountLimit() async throws {
        let directory = try AssetCommandFixture.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let reference = directory.appendingPathComponent("reference.json"), baseline = directory.appendingPathComponent("baseline.json")
        try AssetLibraryFiles.write(AssetCommandFixture.mixedReference(), to: reference)
        try AssetLibraryFiles.write((0..<7).map { AssetLibraryPlan.ExistingPlacement(id: "existing-\($0)",
            assetID: "asset-\($0)", mediaType: "IMAGE", placementType: "APP_SCREENSHOT") }, to: baseline)
        let images = try [(2, 3), (3, 2), (4, 5), (5, 4)].map { try AssetCommandFixture.image(directory, width: $0.0, height: $0.1) }
        let wire = AssetCommandWire(), output = directory.appendingPathComponent("prepared.json")
        let result = await runAssetCommand(AssetCommandFixture.mixedArguments(reference: reference, images: images)
            + ["--locale", "en-US", "--localization-id", "localization", "--baseline", baseline.path, "--output", output.path], wire: wire)
        #expect(result.exitCode != 0 && wire.requests.isEmpty && !FileManager.default.fileExists(atPath: output.path))
    }

    @Test("prepare preserves complete baseline and requires both locale and localization ID")
    func prepareTarget() async throws {
        let directory = try AssetCommandFixture.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let reference = directory.appendingPathComponent("reference.json"), image = try AssetCommandFixture.image(directory)
        let baseline = directory.appendingPathComponent("baseline.json")
        try AssetLibraryFiles.write(AssetCommandFixture.reference(), to: reference)
        try AssetLibraryFiles.write([AssetLibraryPlan.ExistingPlacement(id: "old-placement", assetID: "old-asset", mediaType: "IMAGE", placementType: "APP_SCREENSHOT")], to: baseline)
        let base = AssetCommandFixture.prepareArguments(reference: reference, image: image)
        let wire = AssetCommandWire()
        let result = await runAssetCommand(base + ["--locale", "en-US", "--localization-id", "localization", "--baseline", baseline.path], wire: wire)
        #expect(result.exitCode == 0 && wire.requests.isEmpty)
        guard case .object(let target)? = try result.data()["target"], case .array(let order)? = target["order"],
              case .object(let first) = order[0] else { Issue.record("missing target order"); return }
        #expect(target["locale"] == "en-US" && target["localizationID"] == "localization")
        #expect(order.count == 2 && first["placementID"] == "old-placement")
        let partial = await runAssetCommand(base + ["--locale", "en-US"])
        let partialEnvelope = try partial.envelope()
        #expect(partial.exitCode != 0 && partialEnvelope.error?.code == "usage_error")
    }

    @Test("prepare seals explicit removals with a witness, composes a plan offline and the removal template lists exact facts")
    func prepareRemovalComposeAndFacts() async throws {
        let directory = try AssetCommandFixture.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let reference = directory.appendingPathComponent("reference.json"), image = try AssetCommandFixture.image(directory)
        let baseline = directory.appendingPathComponent("baseline.json"), witness = directory.appendingPathComponent("witness.json")
        try AssetLibraryFiles.write(AssetCommandFixture.reference(), to: reference)
        try AssetLibraryFiles.write([AssetLibraryPlan.ExistingPlacement(id: "old-1", assetID: "shared-1", mediaType: "IMAGE", placementType: "APP_SCREENSHOT"),
            .init(id: "old-2", assetID: "shared-2", mediaType: "IMAGE", placementType: "APP_SCREENSHOT")], to: baseline)
        try AssetLibraryFiles.write([AssetLibraryPlan.ExistingPlacement(id: "live-1", assetID: "shared-1", mediaType: "IMAGE", placementType: "APP_SCREENSHOT")], to: witness)
        let base = AssetCommandFixture.prepareArguments(reference: reference, image: image)
            + ["--locale", "zh-Hans", "--localization-id", "localization", "--baseline", baseline.path]
        let wire = AssetCommandWire()
        // No wildcard and no witness-less removal.
        for invalid in [["--remove", "foreign"], ["--remove", "old-1"],
            ["--witness-localization-id", "live", "--witness-baseline", witness.path]] {
            let rejected = await runAssetCommand(base + invalid, wire: wire)
            #expect(rejected.exitCode != 0)
        }
        let prepared = directory.appendingPathComponent("prepared.json")
        let result = await runAssetCommand(base + ["--remove", "old-1", "--witness-localization-id", "live",
            "--witness-baseline", witness.path, "--output", prepared.path], wire: wire)
        #expect(result.exitCode == 0)
        guard case .object(let target)? = try result.data()["target"], case .array(let order)? = target["order"] else { Issue.record("missing target"); return }
        #expect(target["remove"] == .array(["old-1"]) && order.count == 2 && order[0] == .object(["placementID": "old-2"]))
        let planURL = directory.appendingPathComponent("plan.json")
        let created = await runAssetCommand(["asset-library", "plan", "create", "--prepared", prepared.path, "--reference", reference.path,
            "--app", "synthetic-app", "--library-id", "synthetic-library", "--output", planURL.path], wire: wire)
        #expect(created.exitCode == 0)
        let plan = try AssetLibraryFiles.readPlan(planURL)
        #expect(plan.effects.map(\.action) == [.uploadMedia, .removePlacements, .createPlacements, .orderPlacements])
        var attributes = stat()
        #expect(lstat(planURL.path, &attributes) == 0 && attributes.st_mode & 0o777 == 0o600)
        let journalURL = directory.appendingPathComponent("journal.jsonl"), store = AssetLibraryJournalStore(url: journalURL)
        var journal = try store.start(plan: plan, at: Date())
        let upload = plan.effects[0], grant = try AssetCommandFixture.grant(plan, runID: journal.runID), entry = grant.entries[0]
        let attempt = UUID().uuidString.lowercased(), file = plan.draft.files[0]
        journal = try store.append(plan: plan, expectedHead: journal.head, at: Date(), kind: .intent, effectID: upload.id, attemptID: attempt,
            evidence: ["authorization_id": .string(entry.authorizationID), "authorization_sha256": .string(try CanonicalJSON.sha256(of: entry))])
        journal = try store.append(plan: plan, expectedHead: journal.head, at: Date(), kind: .progress, effectID: upload.id, attemptID: attempt,
            evidence: ["resource_id": "asset-new", "bytes_sent": .int(file.fileSize), "file_sha256": .string(file.sha256)])
        journal = try store.append(plan: plan, expectedHead: journal.head, at: Date(), kind: .completed, effectID: upload.id, attemptID: attempt,
            evidence: ["observation": "matched", "processing_observation": "ready", "resource_id": "asset-new", "file_sha256": .string(file.sha256),
                "spec_id": .string(file.specID), "media_type": "IMAGE", "library_id": "synthetic-library"])
        let template = await runAssetCommand(["asset-library", "plan", "authorization-template", "--plan", planURL.path,
            "--journal", journalURL.path, "--action", "remove_asset_library_placements"], wire: wire)
        #expect(template.exitCode == 0)
        guard case .object(let facts)? = try template.data()["confirmationFacts"], case .array(let removals)? = facts["removals"],
              case .array(let targets)? = facts["targets"], case .object(let summary) = targets[0] else { Issue.record("missing facts"); return }
        #expect(removals == [.object(["placementID": "old-1", "assetID": "shared-1", "mediaType": "IMAGE", "placementType": "APP_SCREENSHOT",
            "localizationID": "localization", "locale": "zh-Hans", "feature": "APP_STORE_VERSIONS", "placementGroup": "synthetic-group"])])
        #expect(summary["keptBaselineIDs"] == .array(["old-2"]) && summary["finalCount"] == .int(2))
        #expect(wire.requests.isEmpty)
    }

    @Test("prepare rejects undecodable bytes and symlink media before any network")
    func prepareInvalidMedia() async throws {
        let directory = try AssetCommandFixture.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let reference = directory.appendingPathComponent("reference.json"), image = directory.appendingPathComponent("invalid.png")
        try AssetLibraryFiles.write(AssetCommandFixture.reference(), to: reference)
        try Data("undecodable".utf8).write(to: image)
        let wire = AssetCommandWire(), invalid = await runAssetCommand(AssetCommandFixture.prepareArguments(reference: reference, image: image), wire: wire)
        #expect(invalid.exitCode != 0 && invalid.stdout.count == 1 && wire.requests.isEmpty)
        let valid = try AssetCommandFixture.image(directory), link = directory.appendingPathComponent("link.png")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: valid)
        let symlink = await runAssetCommand(AssetCommandFixture.prepareArguments(reference: reference, image: link), wire: wire)
        #expect(symlink.exitCode != 0 && symlink.stdout.count == 1 && wire.requests.isEmpty)
    }

    @Test("strict/private artifact failures remain a single machine-readable failure", arguments: ["shape", "public", "symlink", "hash"])
    func artifactFailures(caseName: String) async throws {
        let directory = try AssetCommandFixture.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let (_, path) = try AssetCommandFixture.plan(directory)
        var supplied = path
        if caseName == "public" { #expect(chmod(path.path, 0o644) == 0) }
        else if caseName == "symlink" {
            supplied = directory.appendingPathComponent("link.json")
            try FileManager.default.createSymbolicLink(at: supplied, withDestinationURL: path)
        } else {
            var object = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: path)) as? [String: Any])
            object[caseName == "shape" ? "unreviewedEffect" : "planHash"] = "unaccepted"
            try SecureLocalFile.writePrivate(JSONSerialization.data(withJSONObject: object), to: path.path)
        }
        let wire = AssetCommandWire(), result = await runAssetCommand(["asset-library", "plan", "show", "--plan", supplied.path], wire: wire)
        #expect(result.exitCode != 0 && result.stdout.count == 1 && result.stderr.count == 1)
        #expect(result.stderr.first?.hasPrefix("error(") == true)
        let resultEnvelope = try result.envelope()
        #expect(!resultEnvelope.ok && wire.requests.isEmpty)
    }

    @Test("catalog and parameter metadata expose the actual independent material paths")
    func discovery() async throws {
        let result = await runAssetCommand(["commands", "--all"])
        #expect(result.exitCode == 0)
        let paths = AssetCommandFixture.paths(try result.data()["commands"])
        for path in ["asset-library reference", "asset-library prepare", "asset-library plan create",
            "asset-library plan authorization-template", "asset-library run start", "asset-library run reconcile", "asset-library run cancel"] {
            #expect(paths.contains(path))
        }
        let prepare = await runAssetCommand(["commands", "--path", "asset-library prepare"])
        let prepareData = try prepare.data()
        #expect(prepare.exitCode == 0 && prepareData["path"] == "asset-library prepare")
        guard case .array(let parameters)? = try prepare.data()["parameters"] else { Issue.record("missing prepare metadata"); return }
        let flags = parameters.flatMap { row -> [String] in
            guard case .object(let value) = row else { return [] }
            return AssetLibraryReference.strings(value["names"])
        }
        for flag in ["--reference", "--placement-type", "--placement-group", "--display-class", "--spec-id", "--baseline", "--file"] {
            #expect(flags.contains(flag) && KnownValueOptions.all.contains(flag))
        }
        for flag in ["--profile", "--key-kind", "--key-id", "--private-key"] {
            #expect(flags.contains(flag) && KnownValueOptions.all.contains(flag))
        }
        let reports = await runAssetCommand(["commands", "--all"])
        #expect(AssetCommandFixture.paths(try reports.data()["commands"]).contains("reports subscriptions catalog"))
        #expect(AssetCommandFixture.paths(try reports.data()["commands"]).contains("reports requests list"))
    }

    @Test("all four guide topics resolve on the unified executable", arguments: ["asset-library", "performance", "availability", "subscription-reports"])
    func newGuides(topic: String) async throws {
        let result = await runAssetCommand(["guide", "--topic", topic])
        #expect(result.exitCode == 0 && result.stdout.count == 1)
        #expect(try result.data()["topic"] == .string(topic))
        let wrong = await runAssetCommand(["guide", "--topic", "unknown-topic"])
        let wrongEnvelope = try wrong.envelope()
        #expect(wrong.exitCode != 0 && wrongEnvelope.error?.code == "usage_error")
    }

    @Test("an option value spelling --version is not mistaken for a global version request")
    func optionValueCollision() async throws {
        let directory = try AssetCommandFixture.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let reference = directory.appendingPathComponent("reference.json"), image = try AssetCommandFixture.image(directory)
        try AssetLibraryFiles.write(AssetCommandFixture.reference(), to: reference)
        var arguments = AssetCommandFixture.prepareArguments(reference: reference, image: image)
        let index = try #require(arguments.firstIndex(of: "--spec-id")); arguments[index + 1] = "--version"
        let result = await runAssetCommand(arguments)
        #expect(result.exitCode != 0 && result.stdout.count == 1)
        #expect(try result.envelope().command != "pellar version")
        #expect(try !result.envelope().ok)
    }
}
