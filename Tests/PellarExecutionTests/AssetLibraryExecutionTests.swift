import AVFoundation
import PellarASC
import PellarCore
import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers

@testable import PellarExecution

private final class AssetExecutionClock: @unchecked Sendable {
    private let lock = NSLock()
    private var date = AssetExecutionFixture.now
    func now() -> Date { lock.withLock { date } }
    func advance(_ seconds: TimeInterval) { lock.withLock { date = date.addingTimeInterval(seconds) } }
}
private final class AssetExecutionJournalSnapshot: @unchecked Sendable {
    private let lock = NSLock()
    private var data: Data
    init(_ data: Data) { self.data = data }
    func record(_ data: Data) { lock.withLock { self.data = data } }
    func bytes() -> Data { lock.withLock { data } }
}
private final class AssetExecutionIntentFileSystem: ReleaseJournalFileSystem, @unchecked Sendable {
    private let local = LocalReleaseJournalFileSystem(maximumReadBytes: 16 * 1_024 * 1_024, requiresPrivateOwnership: true)
    private let lock = NSLock()
    private var effectID: String?
    private var hook: (@Sendable (EffectJournalEvent, URL) throws -> Void)?
    private var failClosure = false
    func failNextClosure() { lock.withLock { failClosure = true } }
    func afterNextIntent(effectID: String, hook: @escaping @Sendable (EffectJournalEvent, URL) throws -> Void) {
        lock.withLock { self.effectID = effectID; self.hook = hook }
    }
    func readIfPresent(at url: URL) throws -> Data? { try local.readIfPresent(at: url) }
    func compareAndSwap(at url: URL, expected: Data?, replacement: Data) throws {
        let last = try #require(replacement.split(separator: 0x0a).last)
        let event = try JSONDecoder().decode(EffectJournalEvent.self, from: Data(last))
        let rejectClosure = lock.withLock { () -> Bool in
            guard event.kind == .abortedNoWrite, failClosure else { return false }
            failClosure = false; return true
        }
        if rejectClosure { throw ReleaseJournalError(issues: ["injected closure CAS failure"], fault: .conflict) }
        try local.compareAndSwap(at: url, expected: expected, replacement: replacement)
        let callback = lock.withLock { () -> (@Sendable (EffectJournalEvent, URL) throws -> Void)? in
            guard event.kind == .intent, event.effectID == effectID else { return nil }
            let callback = hook; hook = nil; effectID = nil; return callback
        }
        try callback?(event, url)
    }
}

/// Synthetic requirements deliberately use tiny media. No fixture claims to
/// describe a real Duo screenshot's resolution.
private enum AssetExecutionFixture {
    static let time = "2026-10-07T00:00:00Z"
    static let now = ISO8601DateFormatter().date(from: time)!
    static let group = "synthetic-duo"
    static func reference(feature: String = "APP_STORE_VERSIONS") throws -> AssetLibraryReference {
        let text = #"""
        {"features":[{"featureId":"FEATURE_ID","placementPolicies":[
          {"placementType":"APP_SCREENSHOT","groupLimits":[{"groupIds":["synthetic-duo"],"maxCount":2}]},
          {"placementType":"APP_PREVIEW","groupLimits":[{"groupIds":["synthetic-duo"],"maxCount":1}]}]}],
          "placementProfileGroups":[{"placementProfileGroupId":"synthetic-duo","platform":"IOS","displayClassId":"IPHONE_DUO"}],
          "displayClasses":[{"displayClassId":"IPHONE_DUO","deviceFamily":"IPHONE"}],
          "placementTypes":[
            {"placementTypeId":"APP_SCREENSHOT","acceptsAssetCategories":["APP_SCREENSHOTS_AND_PREVIEWS"],"specMappings":[{"placementGroupId":"synthetic-duo","specs":["tiny-image"]}]},
            {"placementTypeId":"APP_PREVIEW","acceptsAssetCategories":["APP_SCREENSHOTS_AND_PREVIEWS"],"specMappings":[{"placementGroupId":"synthetic-duo","specs":["tiny-video"]}]}],
          "imageSpecs":[{"specId":"tiny-image","dimensions":{"minWidth":2,"maxWidth":2,"minHeight":2,"maxHeight":2},"aspectRatio":"1:1","compatiblePlacementTypes":["APP_SCREENSHOT"],"alphaAllowed":false,"fileExtensions":["png"],"maxFileSize":100000,"mimeTypes":["image/png"]}],
          "videoSpecs":[{"specId":"tiny-video","dimensions":{"minWidth":16,"maxWidth":16,"minHeight":16,"maxHeight":16},"aspectRatio":"1:1","compatiblePlacementTypes":["APP_PREVIEW"],"fileExtensions":["mp4"],"maxFileSize":1000000,"mimeTypes":["video/mp4"],"frameRates":[{"minFps":1,"maxFps":60}],"duration":{"min":"PT0.01S","max":"PT5S"},"audioRequired":false}]}
        """#
        return .init(id: "ref", attributes: try JSONDecoder().decode([String: JSONValue].self,
            from: Data(text.replacingOccurrences(of: "FEATURE_ID", with: feature).utf8)))
    }
    static func selection(video: Bool = false, feature: String = "APP_STORE_VERSIONS") -> AssetLibraryPlan.Selection {
        .init(feature: feature, placementType: video ? "APP_PREVIEW" : "APP_SCREENSHOT",
            placementGroup: group, displayClass: "IPHONE_DUO", platform: "IOS")
    }
    static func root() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("asset-execution-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return root
    }
    static func image(_ root: URL, name: String = "one.png") throws -> URL {
        let url = root.appendingPathComponent(name)
        let context = try #require(CGContext(data: nil, width: 2, height: 2, bitsPerComponent: 8,
            bytesPerRow: 8, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(gray: name == "one.png" ? 0.2 : 0.8, alpha: 1)); context.fill(CGRect(x: 0, y: 0, width: 2, height: 2))
        let image = try #require(context.makeImage())
        let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        #expect(CGImageDestinationFinalize(destination))
        return url
    }
    static func video(_ root: URL, withAudio: Bool = false) async throws -> URL {
        let url = root.appendingPathComponent("tiny.mp4")
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: 16, AVVideoHeightKey: 16])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input,
            sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32ARGB,
                kCVPixelBufferWidthKey as String: 16, kCVPixelBufferHeightKey as String: 16])
        writer.add(input)
        let audioInput = AVAssetWriterInput(mediaType: .audio, outputSettings: [AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 8_000, AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 16_000])
        if withAudio { writer.add(audioInput) }
        #expect(writer.startWriting()); writer.startSession(atSourceTime: .zero)
        for index in 0..<3 {
            var buffer: CVPixelBuffer?
            let status = CVPixelBufferCreate(kCFAllocatorDefault, 16, 16, kCVPixelFormatType_32ARGB, nil, &buffer)
            #expect(status == kCVReturnSuccess)
            let pixel = try #require(buffer)
            CVPixelBufferLockBaseAddress(pixel, []); memset(CVPixelBufferGetBaseAddress(pixel), 60, CVPixelBufferGetDataSize(pixel)); CVPixelBufferUnlockBaseAddress(pixel, [])
            var waits = 0
            while !input.isReadyForMoreMediaData, waits < 100 { try await Task.sleep(nanoseconds: 10_000_000); waits += 1 }
            #expect(adaptor.append(pixel, withPresentationTime: CMTime(value: Int64(index), timescale: 10)))
        }
        input.markAsFinished()
        if withAudio {
            var format = AudioStreamBasicDescription(mSampleRate: 8_000, mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, mBytesPerPacket: 4,
                mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: 1, mBitsPerChannel: 32, mReserved: 0)
            var audioFormat: CMAudioFormatDescription?
            #expect(CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: &format,
                layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil, extensions: nil,
                formatDescriptionOut: &audioFormat) == noErr)
            let formatDescription = try #require(audioFormat)
            var block: CMBlockBuffer?
            #expect(CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil,
                blockLength: 2_400 * 4, blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
                offsetToData: 0, dataLength: 2_400 * 4, flags: 0, blockBufferOut: &block) == noErr)
            let data = try #require(block)
            #expect(CMBlockBufferFillDataBytes(with: 0, blockBuffer: data, offsetIntoDestination: 0, dataLength: 2_400 * 4) == noErr)
            var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 8_000), presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
            var size = 4, sample: CMSampleBuffer?
            #expect(CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: data,
                formatDescription: formatDescription, sampleCount: 2_400, sampleTimingEntryCount: 1,
                sampleTimingArray: &timing, sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample) == noErr)
            var waits = 0
            while !audioInput.isReadyForMoreMediaData, waits < 100 { try await Task.sleep(nanoseconds: 10_000_000); waits += 1 }
            #expect(audioInput.append(try #require(sample))); audioInput.markAsFinished()
        }
        await writer.finishWriting()
        #expect(writer.status == .completed)
        return url
    }
    static func plan(root: URL, target: Bool = false, mixedBaseline: Bool = false, video: Bool = false,
        feature: String = "APP_STORE_VERSIONS") async throws -> AssetLibraryPlan {
        let reference = try reference(feature: feature)
        let source = video ? try await self.video(root) : try image(root)
        let files = try await AssetLibraryPreparation.prepare(reference: reference, selection: selection(video: video, feature: feature),
            mediaType: video ? "VIDEO" : "IMAGE", category: "APP_SCREENSHOTS_AND_PREVIEWS", specID: video ? "tiny-video" : "tiny-image", paths: [source.path])
        let baseline: [AssetLibraryPlan.ExistingPlacement] = mixedBaseline ? [.init(id: "old-preview", assetID: "old-video", mediaType: "VIDEO", placementType: "APP_PREVIEW")] : []
        let targets: [AssetLibraryPlan.Target] = target ? [.init(id: "target", localizationID: "locale", locale: "en-US",
            feature: feature, placementType: "APP_SCREENSHOT", placementGroup: group, displayClass: "IPHONE_DUO", platform: "IOS", baseline: baseline,
            order: files.map { .init(fileID: $0.id) } + baseline.map { .init(placementID: $0.id) })] : []
        return try .create(.init(createdAt: time, appID: "app", libraryID: "library", reference: reference, files: files, targets: targets))
    }
    static func authorization(_ plan: AssetLibraryPlan, journal: AssetLibraryJournal, actions: [AssetLibraryAction], expires: TimeInterval = 3600) throws -> AssetLibraryAuthorization {
        .init(planHash: plan.planHash, runID: journal.runID, entries: try actions.filter { action in
            plan.effects.contains { $0.action == action } }.map { action in
            .init(authorizationID: "grant-" + action.rawValue, action: action, confirmationText: "Explicit fixture consent for \(action.rawValue).",
                authorizedAt: time, expiresAt: ISO8601DateFormatter().string(from: now.addingTimeInterval(expires)),
                scopeSHA256: try AssetLibraryAuthorization.scope(plan: plan, action: action))
        })
    }
    static func ambiguousOrdering(root: URL) async throws -> (plan: AssetLibraryPlan, store: AssetLibraryJournalStore,
        server: AssetExecutionServer, binary: AssetExecutionBinary, execution: AssetLibraryExecution, journal: AssetLibraryJournal) {
        let plan = try await self.plan(root: root, target: true, mixedBaseline: true)
        let store = AssetLibraryJournalStore(url: root.appendingPathComponent("journal.jsonl")), server = AssetExecutionServer(plan)
        let initial = try store.start(plan: plan, at: now), binary = AssetExecutionBinary()
        let execution = AssetLibraryExecution(client: ASCClient(transport: server), binaryTransport: binary, now: { now }, sleep: {})
        await server.loseNextResponse(for: "/v1/appAssetLibraryPlacementOrderingRequests")
        await #expect(throws: OpsError.self) {
            _ = try await execution.execute(plan: plan, store: store,
                authorization: authorization(plan, journal: initial, actions: AssetLibraryAction.allCases), observeOnly: false)
        }
        let journal = try store.load(plan: plan)
        #expect(journal.status(plan: plan) == "unknown" && journal.pending(plan: plan)?.action == .orderPlacements)
        return (plan, store, server, binary, execution, journal)
    }
    static func pendingTarget(root: URL, stage: String, clock: AssetExecutionClock = AssetExecutionClock(),
        fileSystem: (any ReleaseJournalFileSystem)? = nil) async throws ->
        (plan: AssetLibraryPlan, store: AssetLibraryJournalStore, server: AssetExecutionServer,
         binary: AssetExecutionBinary, execution: AssetLibraryExecution, journal: AssetLibraryJournal) {
        let plan = try await self.plan(root: root, target: true, mixedBaseline: true)
        let store = AssetLibraryJournalStore(url: root.appendingPathComponent("journal.jsonl"), fileSystem: fileSystem ??
            LocalReleaseJournalFileSystem(maximumReadBytes: 16 * 1_024 * 1_024, requiresPrivateOwnership: true)), server = AssetExecutionServer(plan)
        let initial = try store.start(plan: plan, at: now), binary = AssetExecutionBinary()
        let execution = AssetLibraryExecution(client: ASCClient(transport: server), binaryTransport: binary,
            now: { clock.now() }, sleep: {})
        let actions: [AssetLibraryAction] = stage == "create" ? [.uploadMedia] : [.uploadMedia, .createPlacements]
        let journal = stage == "upload" ? initial : try await execution.execute(plan: plan, store: store,
            authorization: authorization(plan, journal: initial, actions: actions), observeOnly: false)
        #expect(journal.pending(plan: plan)?.action == (stage == "upload" ? .uploadMedia : stage == "create" ? .createPlacements : .orderPlacements))
        return (plan, store, server, binary, execution, journal)
    }
    static func targetReadPath(_ read: String) -> String {
        read == "localization" ? "/v1/appStoreVersionLocalizations/locale"
            : read == "version" ? "/v1/appStoreVersions/version" : "/v1/appStoreVersionLocalizations/locale/placements"
    }
}

private actor AssetExecutionServer: ASCTransporting {
    private let plan: AssetLibraryPlan
    private var reference: AssetLibraryReference
    private var media: [String: [String: JSONValue]] = [:]
    private var placements: [[String: JSONValue]] = []
    private var requests: [ASCRequest] = []
    private var lostResponsePaths: Set<String> = []
    private var readbackScenario: String?
    private var failedReads: [String: String] = [:]
    private var nextWriteRefusal: Int?
    var processingState = "COMPLETE"
    var versionState = "PREPARE_FOR_SUBMISSION"
    var owner = "app"
    var locale = "en-US"
    private let parentKey: String
    private var hook: (@Sendable (ASCRequest) throws -> Void)?
    init(_ plan: AssetLibraryPlan) {
        self.plan = plan; reference = plan.draft.reference
        parentKey = plan.draft.targets.first.flatMap { AssetLibraryParent(feature: $0.feature)?.relationshipKey } ?? "appStoreVersionLocalization"
        for target in plan.draft.targets { for baseline in target.baseline {
            placements.append(Self.placement(id: baseline.id, asset: baseline.assetID, media: baseline.mediaType,
                type: baseline.placementType, group: target.placementGroup, locale: target.localizationID, parentKey: parentKey))
        } }
    }
    func setHook(_ value: @escaping @Sendable (ASCRequest) throws -> Void) { hook = value }
    func setState(_ value: String) { processingState = value }
    func setParent(state: String? = nil, app: String? = nil, locale: String? = nil) {
        if let state { versionState = state }; if let app { owner = app }; if let locale { self.locale = locale }
    }
    func driftReference() { var attrs = reference.attributes; attrs["futureRequirement"] = .bool(true); reference = .init(id: reference.id, attributes: attrs) }
    func history() -> [ASCRequest] { requests }
    func loseNextResponse(for path: String) { lostResponsePaths.insert(path) }
    func setPlacementReadback(_ scenario: String) { readbackScenario = scenario }
    func clearPlacementReadback() { readbackScenario = nil }
    func failNextRead(path: String, failure: String) { failedReads[path] = failure }
    func refuseNextWrite(status: Int) { nextWriteRefusal = status }
    func placementOrder() -> [String] { placements.compactMap { AssetLibraryReference.string($0["id"]) } }
    func seedRecordedMedia(_ file: AssetLibraryPlan.File, id: String) { media[id] = attributes(file) }
    func replacePlacementAsset(id: String) {
        if let index = placements.firstIndex(where: { $0["id"] == .string(id) }), case .object(var relations)? = placements[index]["relationships"] {
            relations["image"] = Self.relationship("foreign-asset", "appAssetLibraryImages"); placements[index]["relationships"] = .object(relations)
        }
    }
    func send(_ request: ASCRequest) async throws -> ASCResponse {
        requests.append(request); try hook?(request)
        if request.method != "GET", let status = nextWriteRefusal {
            nextWriteRefusal = nil
            return .init(statusCode: status, headers: ["retry-after": "4"])
        }
        if request.method == "GET", let failure = failedReads.removeValue(forKey: request.path) {
            if failure == "transport" { throw URLError(.networkConnectionLost) }
            return .init(statusCode: 429, headers: ["Retry-After": "4"])
        }
        if request.path == "/v1/apps/app/assetLibrary" { return try response(["id": "library", "type": "appAssetLibraries"]) }
        if request.path == "/v1/appAssetLibraryRefData/ref" {
            return try response(["id": .string(reference.id), "type": "appAssetLibraryRefData", "attributes": .object(reference.attributes)])
        }
        if request.path == "/v1/appStoreVersionLocalizations/locale" { return try response(["id": "locale", "type": "appStoreVersionLocalizations", "attributes": .object(["locale": .string(locale)]),
            "relationships": .object(["appStoreVersion": Self.relationship("version", "appStoreVersions")])]) }
        if request.path == "/v1/appStoreVersions/version" { return try response(["id": "version", "type": "appStoreVersions", "attributes": .object(["appStoreState": .string(versionState)]),
            "relationships": .object(["app": Self.relationship(owner, "apps")])]) }
        if ["/v1/appStoreVersionLocalizations/locale/placements", "/v1/appCustomProductPageLocalizations/locale/placements",
            "/v1/appStoreVersionExperimentTreatmentLocalizations/locale/placements"].contains(request.path) {
            #expect(request.path == "/v1/\(parentKey)s/locale/placements")
            return try placementListing(request)
        }
        // Custom product page chain: localization -> version -> page -> app.
        if request.path == "/v1/appCustomProductPageLocalizations/locale" { return try response(["id": "locale", "type": "appCustomProductPageLocalizations",
            "attributes": .object(["locale": .string(locale)]), "relationships": .object(["appCustomProductPageVersion": Self.relationship("cpp-version", "appCustomProductPageVersions")])]) }
        if request.path == "/v1/appCustomProductPageVersions/cpp-version" { return try response(["id": "cpp-version", "type": "appCustomProductPageVersions",
            "attributes": .object(["state": .string(versionState)]), "relationships": .object(["appCustomProductPage": Self.relationship("cpp-page", "appCustomProductPages")])]) }
        if request.path == "/v1/appCustomProductPages/cpp-page" { return try response(["id": "cpp-page", "type": "appCustomProductPages",
            "relationships": .object(["app": Self.relationship(owner, "apps")])]) }
        // Experiment chain: treatment localization -> treatment -> v2 experiment -> app.
        if request.path == "/v1/appStoreVersionExperimentTreatmentLocalizations/locale" { return try response(["id": "locale", "type": "appStoreVersionExperimentTreatmentLocalizations",
            "attributes": .object(["locale": .string(locale)]), "relationships": .object(["appStoreVersionExperimentTreatment": Self.relationship("treatment", "appStoreVersionExperimentTreatments")])]) }
        if request.path == "/v1/appStoreVersionExperimentTreatments/treatment" { return try response(["id": "treatment", "type": "appStoreVersionExperimentTreatments",
            "relationships": .object(["appStoreVersionExperimentV2": Self.relationship("experiment", "appStoreVersionExperiments")])]) }
        if request.path == "/v2/appStoreVersionExperiments/experiment" { return try response(["id": "experiment", "type": "appStoreVersionExperiments",
            "attributes": .object(["state": .string(versionState)]), "relationships": .object(["app": Self.relationship(owner, "apps")])]) }
        if request.method == "POST", ["/v1/appAssetLibraryImages", "/v1/appAssetLibraryVideos"].contains(request.path) {
            let body = try bodyData(request); let attrs = try #require(AssetLibraryReference.objects(.array([body["attributes"] ?? .null])).first)
            let file = try #require(plan.draft.files.first { .string($0.fileName) == attrs["fileName"] })
            let id = "asset-\(media.count + 1)"; var values = attributes(file)
            values["uploadOperations"] = .array([.object(["method": "PUT", "url": "https://upload.example.invalid/material",
                "offset": 0, "length": .int(file.fileSize), "requestHeaders": .array([])])])
            media[id] = values
            try loseResponseIfRequested(request)
            return try response(["id": .string(id), "type": .string(file.mediaType == "IMAGE" ? "appAssetLibraryImages" : "appAssetLibraryVideos"), "attributes": .object(values)])
        }
        if request.path.hasPrefix("/v1/appAssetLibraryImages/") || request.path.hasPrefix("/v1/appAssetLibraryVideos/") {
            let id = request.path.split(separator: "/").last.map(String.init)!
            let attrs = try #require(media[id]); let type = request.path.contains("Images") ? "appAssetLibraryImages" : "appAssetLibraryVideos"
            if request.method == "PATCH" {
                let body = try bodyData(request); #expect(body["attributes"] == .object(["uploaded": .bool(true)]))
            }
            var updated = attrs; updated["state"] = .string(processingState)
            return try response(["id": .string(id), "type": .string(type), "attributes": .object(updated)])
        }
        if request.path == "/v1/appAssetLibraryPlacements", request.method == "POST" {
            let body = try bodyData(request); let attrs = try #require(Self.object(body["attributes"])); let relations = try #require(Self.object(body["relationships"]))
            let image = Self.relationshipID(relations["image"]); let video = Self.relationshipID(relations["video"])
            #expect(Self.relationshipID(relations[parentKey]) == "locale" && relations.count == 2)
            let placement = Self.placement(id: "placement-\(placements.count + 1)", asset: try #require(image ?? video), media: image == nil ? "VIDEO" : "IMAGE",
                type: try #require(AssetLibraryReference.string(attrs["placementType"])), group: try #require(AssetLibraryReference.string(attrs["placementGroup"])), locale: "locale", parentKey: parentKey)
            placements.append(placement); try loseResponseIfRequested(request); return try response(placement)
        }
        if request.path.hasPrefix("/v1/appAssetLibraryPlacements/") {
            return try response(try #require(placements.first { $0["id"] == .string(request.path.split(separator: "/").last.map(String.init)!) }))
        }
        if request.path == "/v1/appAssetLibraryPlacementOrderingRequests", request.method == "POST" {
            let body = try bodyData(request); let relationships = try #require(Self.object(body["relationships"]))
            #expect(Self.relationshipID(relationships[parentKey]) == "locale" && relationships.count == 2)
            let order = try #require(Self.object(relationships["orderedPlacements"]))
            let ids = AssetLibraryReference.objects(order["data"]).compactMap { AssetLibraryReference.string($0["id"]) }
            placements = try ids.map { id in try #require(placements.first { $0["id"] == .string(id) }) }
            try loseResponseIfRequested(request)
            return try response(["id": "order-1", "type": "appAssetLibraryPlacementOrderingRequests"])
        }
        throw OpsError(code: .internalError, message: "Unexpected fixture request \(request.method) \(request.path)")
    }
    private func loseResponseIfRequested(_ request: ASCRequest) throws {
        if lostResponsePaths.remove(request.path) != nil { throw URLError(.networkConnectionLost) }
    }
    private func placementListing(_ request: ASCRequest) throws -> ASCResponse {
        var items = placements.filter { request.query["filter[placementGroup]"] == nil || Self.attr($0, "placementGroup") == request.query["filter[placementGroup]"] }
        var next: String?
        switch readbackScenario {
        case "partialOrder": items.reverse()
        case "missing": items.removeLast()
        case "extra": var extra = items[0]; extra["id"] = "foreign-placement"; items.append(extra)
        case "duplicate": items[1] = items[0]
        case "paginationExtra", "paginationUnavailable":
            if request.query["cursor"] == nil {
                next = "https://api.appstoreconnect.apple.com/v1/appStoreVersionLocalizations/locale/placements?cursor=remaining"
            } else if readbackScenario == "paginationUnavailable" {
                throw URLError(.timedOut)
            } else {
                var extra = items[0]; extra["id"] = "foreign-placement"; items = [extra]
            }
        case "resourceType": items[0]["type"] = "foreignPlacements"
        case "newAsset", "baselineAsset", "localization":
            let index = readbackScenario == "baselineAsset" ? items.count - 1 : 0
            var relationships = try #require(Self.object(items[index]["relationships"]))
            if readbackScenario == "localization" {
                relationships[parentKey] = Self.relationship("foreign-locale", parentKey + "s")
            } else {
                let video = Self.attr(items[index], "mediaType") == "VIDEO"
                relationships[video ? "video" : "image"] = Self.relationship("foreign-asset", video ? "appAssetLibraryVideos" : "appAssetLibraryImages")
            }
            items[index]["relationships"] = .object(relationships)
        case "mediaType", "placementType", "group", "state":
            var attributes = try #require(Self.object(items[0]["attributes"]))
            let key = readbackScenario == "group" ? "placementGroup" : readbackScenario!
            attributes[key] = readbackScenario == "mediaType" ? "VIDEO" : "FOREIGN"
            items[0]["attributes"] = .object(attributes)
        default: break
        }
        var document: [String: JSONValue] = ["data": .array(items.map(JSONValue.object))]
        if let next { document["links"] = .object(["next": .string(next)]) }
        return .init(statusCode: 200, body: try CanonicalJSON.data(for: JSONValue.object(document)))
    }
    private func attributes(_ file: AssetLibraryPlan.File) -> [String: JSONValue] {
        ["fileName": .string(file.fileName), "fileSize": .int(file.fileSize), "category": .string(file.category), "specId": .string(file.specID), "state": .string(processingState)]
    }
    private func response(_ data: [String: JSONValue]) throws -> ASCResponse { .init(statusCode: 200, body: try CanonicalJSON.data(for: JSONValue.object(["data": .object(data)]))) }
    private func bodyData(_ request: ASCRequest) throws -> [String: JSONValue] {
        let object = try JSONDecoder().decode([String: JSONValue].self, from: try #require(request.body))
        return try #require(Self.object(object["data"]))
    }
    private static func object(_ value: JSONValue?) -> [String: JSONValue]? { if case .object(let result)? = value { return result }; return nil }
    private static func relationshipID(_ value: JSONValue?) -> String? { object(value).flatMap { object($0["data"]) }.flatMap { AssetLibraryReference.string($0["id"]) } }
    private static func attr(_ value: [String: JSONValue], _ key: String) -> String? { object(value["attributes"]).flatMap { AssetLibraryReference.string($0[key]) } }
    private static func relationship(_ id: String, _ type: String) -> JSONValue { .object(["data": .object(["id": .string(id), "type": .string(type)])]) }
    private static func placement(id: String, asset: String, media: String, type: String, group: String, locale: String,
        parentKey: String) -> [String: JSONValue] {
        ["id": .string(id), "type": "appAssetLibraryPlacements", "attributes": .object(["mediaType": .string(media), "placementType": .string(type),
            "placementGroup": .string(group), "state": "PARENT_PREPARE_FOR_SUBMISSION"]), "relationships": .object([
                media == "IMAGE" ? "image" : "video": relationship(asset, media == "IMAGE" ? "appAssetLibraryImages" : "appAssetLibraryVideos"),
                parentKey: relationship(locale, parentKey + "s")])]
    }
}
private actor AssetExecutionBinary: BuildUploadBinaryTransporting {
    private var payloads: [Data] = []
    private let hook: @Sendable () throws -> Void
    init(hook: @escaping @Sendable () throws -> Void = {}) { self.hook = hook }
    func upload(operation: ASCUploadOperation, bytes: Data) async throws -> BuildUploadBinaryResponse {
        payloads.append(bytes); try hook(); return .init(statusCode: 200)
    }
    func bytes() -> [Data] { payloads }
}

@Suite("independent Asset Library execution")
struct AssetLibraryExecutionTests {
    @Test("a refused or rate-limited first Asset Library request closes; anything else stays unknown", arguments: [409, 429, 503])
    func firstWriteRefusal(_ status: Int) async throws {
        let root = try AssetExecutionFixture.root(); defer { try? FileManager.default.removeItem(at: root) }
        let clock = AssetExecutionClock()
        let context = try await AssetExecutionFixture.pendingTarget(root: root, stage: "upload", clock: clock)
        let effect = try #require(context.journal.pending(plan: context.plan))
        let grant = try AssetExecutionFixture.authorization(context.plan, journal: context.journal, actions: [effect.action])
        await context.server.refuseNextWrite(status: status)
        do {
            _ = try await context.execution.execute(plan: context.plan, store: context.store, authorization: grant, observeOnly: false)
            Issue.record("Expected the first request to fail")
        } catch let error as OpsError { #expect(error.details?["httpStatus"] == .int(status)) }
        let journal = try context.store.load(plan: context.plan)
        let closed = status != 503
        #expect(journal.status(plan: context.plan) == (closed ? "awaiting_authorization" : "unknown"))
        #expect(journal.events.last?.kind == (closed ? .abortedNoWrite : .unknown))
        #expect(journal.events.last?.evidence["write_attempt_count"] == .int(1))
        func writes() async -> Int { await context.server.history().filter { $0.method != "GET" }.count }
        guard closed else {
            _ = try await context.execution.execute(plan: context.plan, store: context.store, authorization: grant, observeOnly: false)
            #expect(await writes() == 1)
            return
        }
        #expect(journal.events.last?.evidence["http_status"] == .int(status))
        #expect((journal.events.last?.evidence["retry_not_before"] != nil) == (status == 429))
        await #expect(throws: OpsError.self) {
            _ = try await context.execution.execute(plan: context.plan, store: context.store, authorization: grant, observeOnly: false)
        }
        let entry = AssetLibraryAuthorization.Entry(authorizationID: "new-explicit-grant", action: effect.action,
            confirmationText: "Explicit new fixture consent after the closed attempt.",
            authorizedAt: ISO8601DateFormatter().string(from: clock.now()),
            expiresAt: ISO8601DateFormatter().string(from: clock.now().addingTimeInterval(3600)),
            scopeSHA256: try AssetLibraryAuthorization.scope(plan: context.plan, action: effect.action))
        let renewed = AssetLibraryAuthorization(planHash: context.plan.planHash, runID: journal.runID, entries: [entry])
        if status == 429 {
            do {
                _ = try await context.execution.execute(plan: context.plan, store: context.store, authorization: renewed, observeOnly: false)
                Issue.record("A new attempt must wait for the recorded Retry-After")
            } catch let error as OpsError {
                #expect(error.code == .rateLimited && error.details?["retryAfterSeconds"] == .int(4))
            }
            #expect(try context.store.load(plan: context.plan).head == journal.head)
            #expect(await writes() == 1)
            clock.advance(4)
        }
        let result = try await context.execution.execute(plan: context.plan, store: context.store, authorization: renewed, observeOnly: false)
        #expect(result.completed(effect.id) != nil)
        #expect(await writes() > 1)
    }

    @Test("expiry after durable intent closes only the undispatched attempt and a new exact grant resumes",
          arguments: ["upload", "create", "order"])
    func expiresAfterDurableIntent(stage: String) async throws {
        let root = try AssetExecutionFixture.root(); defer { try? FileManager.default.removeItem(at: root) }
        let clock = AssetExecutionClock(), fs = AssetExecutionIntentFileSystem()
        let context = try await AssetExecutionFixture.pendingTarget(root: root, stage: stage, clock: clock, fileSystem: fs)
        let effect = try #require(context.journal.pending(plan: context.plan))
        let grant = try AssetExecutionFixture.authorization(context.plan, journal: context.journal, actions: [effect.action], expires: 1)
        fs.afterNextIntent(effectID: effect.id) { intent, url in
            #expect(clock.now() == AssetExecutionFixture.now)
            #expect(intent.kind == .intent && intent.evidence["authorization_id"] == .string(grant.entries[0].authorizationID))
            let durableBytes = try Data(contentsOf: url)
            let intentBytes = try CanonicalJSON.data(for: intent)
            #expect(durableBytes.range(of: intentBytes) != nil)
            clock.advance(2)
        }
        let before = await context.server.history(), binaryBefore = await context.binary.bytes()
        do {
            _ = try await context.execution.execute(plan: context.plan, store: context.store, authorization: grant, observeOnly: false)
            Issue.record("Expected first-write gate expiry")
        } catch let error as OpsError { #expect(error.code == .authorizationError) }
        let closed = try context.store.load(plan: context.plan)
        let original = try #require(closed.events.last { $0.kind == .intent && $0.effectID == effect.id })
        #expect(closed.events.last?.kind.rawValue == "aborted_no_write")
        #expect(closed.events.last?.attemptID == original.attemptID)
        #expect(closed.events.last?.evidence["write_attempt_count"] == .int(0))
        #expect(closed.status(plan: context.plan) == "awaiting_authorization" && closed.intent(effect.id) == nil)
        #expect(closed.evidence(effect.id).isEmpty)
        #expect(!closed.events.contains { $0.effectID == effect.id && $0.kind == .unknown })
        #expect(await context.server.history().dropFirst(before.count).allSatisfy { $0.method == "GET" })
        #expect(await context.binary.bytes() == binaryBefore)
        let closedBytes = try Data(contentsOf: context.store.url)
        let observed = try await context.execution.execute(plan: context.plan, store: context.store, authorization: nil, observeOnly: true)
        #expect(observed.head == closed.head && observed.status(plan: context.plan) == "awaiting_authorization")
        do {
            _ = try await context.execution.execute(plan: context.plan, store: context.store, authorization: grant, observeOnly: false)
            Issue.record("Expired original grant must not restart the closed attempt")
        } catch let error as OpsError { #expect(error.code == .authorizationError) }
        #expect(try Data(contentsOf: context.store.url) == closedBytes)
        let newEntry = AssetLibraryAuthorization.Entry(authorizationID: "new-explicit-grant", action: effect.action,
            confirmationText: "Explicit new fixture consent after no-write closure.",
            authorizedAt: ISO8601DateFormatter().string(from: clock.now()),
            expiresAt: ISO8601DateFormatter().string(from: clock.now().addingTimeInterval(3600)),
            scopeSHA256: try AssetLibraryAuthorization.scope(plan: context.plan, action: effect.action))
        let renewed = AssetLibraryAuthorization(planHash: context.plan.planHash, runID: closed.runID, entries: [newEntry])
        let result = try await context.execution.execute(plan: context.plan, store: context.store, authorization: renewed, observeOnly: false)
        #expect(result.completed(effect.id) != nil && result.runID == closed.runID)
        #expect(result.completed(effect.id)?.attemptID != original.attemptID)
        #expect(result.events.prefix(closed.events.count) == closed.events[...])
        #expect(try Data(contentsOf: context.store.url).starts(with: closedBytes))
        let attempts = result.events.filter { $0.effectID == effect.id && $0.kind == .intent }
        #expect(attempts.count == 2 && Set(attempts.compactMap(\.attemptID)).count == 2)
        let writePath = stage == "upload" ? "/v1/appAssetLibraryImages"
            : stage == "create" ? "/v1/appAssetLibraryPlacements" : "/v1/appAssetLibraryPlacementOrderingRequests"
        #expect(await context.server.history().dropFirst(before.count).filter { $0.method == "POST" && $0.path == writePath }.count == 1)
        #expect(result.evidence(effect.id)["authorization_id"] == .string(newEntry.authorizationID))
    }

    @Test("failed no-write closure preserves the original intent or newer cancellation/evidence without dispatch",
          arguments: ["upload", "create", "order"], ["cas", "concurrentUnknown"])
    func firstGateClosureConflict(stage: String, conflict: String) async throws {
        let root = try AssetExecutionFixture.root(); defer { try? FileManager.default.removeItem(at: root) }
        let clock = AssetExecutionClock(), fs = AssetExecutionIntentFileSystem()
        let context = try await AssetExecutionFixture.pendingTarget(root: root, stage: stage, clock: clock, fileSystem: fs)
        let effect = try #require(context.journal.pending(plan: context.plan))
        let grant = try AssetExecutionFixture.authorization(context.plan, journal: context.journal, actions: [effect.action], expires: 1)
        let snapshot = AssetExecutionJournalSnapshot(try Data(contentsOf: context.store.url))
        fs.afterNextIntent(effectID: effect.id) { intent, url in
            if conflict == "cas" { fs.failNextClosure() }
            else {
                let fresh = try context.store.load(plan: context.plan)
                _ = try context.store.append(plan: context.plan, expectedHead: fresh.head, at: clock.now(),
                    kind: conflict == "cancel" ? .cancelled : .unknown,
                    effectID: conflict == "cancel" ? nil : effect.id,
                    attemptID: conflict == "cancel" ? nil : intent.attemptID,
                    evidence: conflict == "cancel" ? [:] : ["write_attempt_count": .int(0)])
            }
            snapshot.record(try Data(contentsOf: url))
            clock.advance(2)
        }
        let before = await context.server.history(), binaryBefore = await context.binary.bytes()
        do {
            _ = try await context.execution.execute(plan: context.plan, store: context.store, authorization: grant, observeOnly: false)
            Issue.record("Expected closure to preserve its original CAS boundary")
        } catch let error as OpsError {
            #expect(error.code == .interactionRequired)
            #expect(error.details?["nextAction"] == .string("reload_material_run"))
            guard case .object(let evidence)? = error.details?["recovery_evidence"] else { Issue.record("missing zero-dispatch evidence"); return }
            #expect(evidence["first_write_dispatched"] == false && evidence["write_attempt_count"] == .int(0))
        }
        let preserved = try context.store.load(plan: context.plan)
        #expect(try Data(contentsOf: context.store.url) == snapshot.bytes())
        #expect(!preserved.events.contains { $0.kind == .abortedNoWrite })
        #expect(preserved.status(plan: context.plan) == (conflict == "cancel" ? "cancelled" : "unknown"))
        #expect(preserved.intent(effect.id) != nil && preserved.completed(effect.id) == nil)
        #expect(await context.server.history().dropFirst(before.count).allSatisfy { $0.method == "GET" })
        #expect(await context.binary.bytes() == binaryBefore)
    }

    @Test("pre-write target reads fail without an ambiguous intent and the original run resumes once",
          arguments: ["create", "order"], [
            "localization-transport", "version-transport", "placements-transport",
            "localization-429", "version-429", "placements-429",
          ])
    func targetReadFailure(stage: String, reason: String) async throws {
        let root = try AssetExecutionFixture.root(); defer { try? FileManager.default.removeItem(at: root) }
        let context = try await AssetExecutionFixture.pendingTarget(root: root, stage: stage)
        let effect = try #require(context.journal.pending(plan: context.plan))
        let grant = try AssetExecutionFixture.authorization(context.plan, journal: context.journal, actions: [effect.action])
        let path = AssetExecutionFixture.targetReadPath(String(reason.split(separator: "-")[0]))
        let failure = reason.hasSuffix("429") ? "429" : "transport"
        await context.server.failNextRead(path: path, failure: failure)
        let journalBytes = try Data(contentsOf: context.store.url)
        let before = await context.server.history(), binaryBefore = await context.binary.bytes()
        do {
            _ = try await context.execution.execute(plan: context.plan, store: context.store, authorization: grant, observeOnly: false)
            Issue.record("Expected a target pre-write read failure")
        } catch {
            if failure == "429" { #expect((error as? OpsError)?.code == .rateLimited) }
        }
        let stopped = try context.store.load(plan: context.plan)
        #expect(stopped.head == context.journal.head)
        #expect(try Data(contentsOf: context.store.url) == journalBytes)
        #expect(stopped.status(plan: context.plan) == "awaiting_authorization")
        #expect(stopped.intent(effect.id) == nil)
        #expect(!stopped.events.contains { $0.effectID == effect.id && $0.kind == .unknown })
        #expect(await context.server.history().dropFirst(before.count).allSatisfy { $0.method == "GET" })
        #expect(await context.binary.bytes() == binaryBefore)
        let resumed = try await context.execution.execute(plan: context.plan, store: context.store, authorization: grant, observeOnly: false)
        #expect(resumed.runID == context.journal.runID && resumed.completed(effect.id) != nil)
        #expect(resumed.events.prefix(context.journal.events.count) == context.journal.events[...])
        let writePath = stage == "create" ? "/v1/appAssetLibraryPlacements" : "/v1/appAssetLibraryPlacementOrderingRequests"
        #expect(await context.server.history().dropFirst(before.count).filter { $0.method == "POST" && $0.path == writePath }.count == 1)
    }

    @Test("pre-write reads cannot carry an expired grant or stale journal into a new intent",
          arguments: ["create", "order"], [
            "localization-expiry", "version-expiry", "placements-expiry",
            "localization-cancel", "version-cancel", "placements-cancel",
            "localization-head", "version-head", "placements-head",
          ])
    func targetReadBoundary(stage: String, reason: String) async throws {
        let root = try AssetExecutionFixture.root(); defer { try? FileManager.default.removeItem(at: root) }
        let clock = AssetExecutionClock(), context = try await AssetExecutionFixture.pendingTarget(root: root, stage: stage, clock: clock)
        let effect = try #require(context.journal.pending(plan: context.plan))
        let grant = try AssetExecutionFixture.authorization(context.plan, journal: context.journal, actions: [effect.action], expires: 1)
        let path = AssetExecutionFixture.targetReadPath(String(reason.split(separator: "-")[0]))
        let mode = String(reason.split(separator: "-")[1]), entry = grant.entries[0]
        let snapshot = AssetExecutionJournalSnapshot(try Data(contentsOf: context.store.url))
        let concurrentAttempt = "22222222-2222-4222-8222-222222222222"
        await context.server.setHook { request in if request.method == "GET", request.path == path {
            if mode == "expiry" { clock.advance(2); return }
            let current = try context.store.load(plan: context.plan)
            if mode == "cancel" {
                try context.store.append(plan: context.plan, expectedHead: current.head, at: clock.now(), kind: .cancelled,
                    evidence: ["reason": "fixture cancelled during pre-write read"])
            } else {
                // A different worker may own the original effect while these
                // GETs await. Preserve its intent, without adding our own.
                var evidence: [String: JSONValue] = ["authorization_id": .string(entry.authorizationID),
                    "authorization_sha256": .string(try CanonicalJSON.sha256(of: entry))]
                if stage == "order" {
                    evidence["target_id"] = "target"; evidence["ordered_placement_ids"] = .array(["placement-2", "old-preview"])
                }
                try context.store.append(plan: context.plan, expectedHead: current.head, at: clock.now(), kind: .intent,
                    effectID: effect.id, attemptID: concurrentAttempt, evidence: evidence)
            }
            snapshot.record(try Data(contentsOf: context.store.url))
        } }
        let before = await context.server.history(), binaryBefore = await context.binary.bytes()
        do {
            _ = try await context.execution.execute(plan: context.plan, store: context.store, authorization: grant, observeOnly: false)
            Issue.record("Expected expired or changed pre-write preparation")
        } catch let error as OpsError {
            #expect(error.code == (mode == "expiry" ? .authorizationError : .interactionRequired))
        }
        let stopped = try context.store.load(plan: context.plan)
        #expect(try Data(contentsOf: context.store.url) == snapshot.bytes())
        #expect(!stopped.events.contains { $0.effectID == effect.id && $0.kind == .unknown })
        if mode == "head" {
            #expect(stopped.intent(effect.id)?.attemptID == concurrentAttempt)
            #expect(stopped.events.count == context.journal.events.count + 1)
        } else {
            #expect(stopped.intent(effect.id) == nil)
            #expect(mode == "cancel" ? stopped.cancelled : stopped.head == context.journal.head)
        }
        #expect(await context.server.history().dropFirst(before.count).allSatisfy { $0.method == "GET" })
        #expect(await context.binary.bytes() == binaryBefore)
    }

    @Test("ordering applied before response loss reconciles the original sealed scope using only GET")
    func orderingResponseLoss() async throws {
        let root = try AssetExecutionFixture.root(); defer { try? FileManager.default.removeItem(at: root) }
        let plan = try await AssetExecutionFixture.plan(root: root, target: true, mixedBaseline: true)
        let store = AssetLibraryJournalStore(url: root.appendingPathComponent("journal.jsonl")), server = AssetExecutionServer(plan)
        let initial = try store.start(plan: plan, at: AssetExecutionFixture.now), binary = AssetExecutionBinary()
        let execution = AssetLibraryExecution(client: ASCClient(transport: server), binaryTransport: binary,
            now: { AssetExecutionFixture.now }, sleep: {})
        let grant = try AssetExecutionFixture.authorization(plan, journal: initial, actions: AssetLibraryAction.allCases)
        await server.setHook { request in if request.path == "/v1/appAssetLibraryPlacementOrderingRequests" {
            let durable = try store.load(plan: plan).events.last
            #expect(durable?.kind == .intent)
            #expect(durable?.evidence["target_id"] == .string("target"))
            #expect(durable?.evidence["ordered_placement_ids"] == .array(["placement-2", "old-preview"]))
        } }
        await server.loseNextResponse(for: "/v1/appAssetLibraryPlacementOrderingRequests")
        await #expect(throws: OpsError.self) {
            _ = try await execution.execute(plan: plan, store: store, authorization: grant, observeOnly: false)
        }
        let unknown = try store.load(plan: plan), effect = try #require(unknown.pending(plan: plan))
        #expect(effect.action == .orderPlacements)
        #expect(unknown.status(plan: plan) == "unknown")
        let intent = try #require(unknown.intent(effect.id)), sealed = unknown.evidence(effect.id)
        #expect(sealed["resource_id"] == nil)
        #expect(sealed["target_id"] == .string("target"))
        #expect(sealed["ordered_placement_ids"] == .array(["placement-2", "old-preview"]))
        #expect(await server.placementOrder() == ["placement-2", "old-preview"])
        let before = await server.history(), binaryBefore = await binary.bytes()
        #expect(before.filter { $0.method == "POST" && $0.path == "/v1/appAssetLibraryPlacementOrderingRequests" }.count == 1)
        let result = try await execution.execute(plan: plan, store: store, authorization: nil, observeOnly: true)
        #expect(result.finished && result.status(plan: plan) == "complete")
        let completed = try #require(result.completed(effect.id))
        #expect(completed.attemptID == intent.attemptID)
        #expect(completed.evidence["target_id"] == sealed["target_id"])
        #expect(completed.evidence["ordered_placement_ids"] == sealed["ordered_placement_ids"])
        #expect(completed.evidence["resource_id"] == nil)
        #expect(result.events.prefix(unknown.events.count) == unknown.events[...])
        let observations = Array(await server.history().dropFirst(before.count))
        #expect(observations.allSatisfy { $0.method == "GET" })
        #expect(observations.contains { $0.path == "/v1/appStoreVersionLocalizations/locale/placements" && $0.query["filter[placementGroup]"] == AssetExecutionFixture.group })
        #expect(await binary.bytes() == binaryBefore)
    }

    @Test("only a complete exact ordering readback can resolve response loss", arguments: [
        "partialOrder", "missing", "extra", "duplicate", "paginationExtra", "paginationUnavailable",
        "resourceType", "newAsset", "baselineAsset", "mediaType", "placementType", "group", "localization", "state",
    ])
    func orderingReadbackMismatch(reason: String) async throws {
        let root = try AssetExecutionFixture.root(); defer { try? FileManager.default.removeItem(at: root) }
        let context = try await AssetExecutionFixture.ambiguousOrdering(root: root)
        let effect = try #require(context.journal.pending(plan: context.plan))
        await context.server.setPlacementReadback(reason)
        let before = await context.server.history(), binaryBefore = await context.binary.bytes()
        if reason == "paginationUnavailable" {
            await #expect(throws: URLError.self) {
                _ = try await context.execution.execute(plan: context.plan, store: context.store, authorization: nil, observeOnly: true)
            }
        } else {
            let result = try await context.execution.execute(plan: context.plan, store: context.store, authorization: nil, observeOnly: true)
            #expect(result.head == context.journal.head)
        }
        let retained = try context.store.load(plan: context.plan)
        #expect(retained.head == context.journal.head && retained.status(plan: context.plan) == "unknown")
        #expect(retained.completed(effect.id) == nil && !retained.finished)
        #expect(await context.server.history().dropFirst(before.count).allSatisfy { $0.method == "GET" })
        #expect(await context.binary.bytes() == binaryBefore)
    }

    @Test("ordering recovery cannot replace existing durable scope with a newly matching list", arguments: [
        "target", "missingTarget", "missingOrder", "reordered", "duplicate", "foreign", "restored",
    ])
    func orderingEvidenceMismatch(reason: String) async throws {
        let root = try AssetExecutionFixture.root(); defer { try? FileManager.default.removeItem(at: root) }
        let context = try await AssetExecutionFixture.ambiguousOrdering(root: root)
        let effect = try #require(context.journal.pending(plan: context.plan)), intent = try #require(context.journal.intent(effect.id))
        var evidence = context.journal.evidence(effect.id)
        switch reason {
        case "target": evidence["target_id"] = "foreign-target"
        case "missingTarget": evidence["target_id"] = .null
        case "missingOrder": evidence["ordered_placement_ids"] = .null
        case "reordered": evidence["ordered_placement_ids"] = .array(["old-preview", "placement-2"])
        case "duplicate": evidence["ordered_placement_ids"] = .array(["placement-2", "placement-2"])
        default: evidence["ordered_placement_ids"] = .array(["foreign-placement", "old-preview"])
        }
        var unknown = try context.store.append(plan: context.plan, expectedHead: context.journal.head, at: AssetExecutionFixture.now,
            kind: .unknown, effectID: effect.id, attemptID: intent.attemptID, evidence: evidence)
        if reason == "restored" {
            evidence = context.journal.evidence(effect.id)
            unknown = try context.store.append(plan: context.plan, expectedHead: unknown.head, at: AssetExecutionFixture.now,
                kind: .unknown, effectID: effect.id, attemptID: intent.attemptID, evidence: evidence)
        }
        let before = await context.server.history()
        #expect(await context.server.placementOrder() == ["placement-2", "old-preview"])
        let result = try await context.execution.execute(plan: context.plan, store: context.store, authorization: nil, observeOnly: true)
        #expect(result.head == unknown.head && result.status(plan: context.plan) == "unknown")
        #expect(result.evidence(effect.id) == evidence)
        #expect(await context.server.history().dropFirst(before.count).allSatisfy { $0.method == "GET" && $0.path == "/v1/apps/app/assetLibrary" })
    }

    @Test("intent-only process interruption recovers only the deterministic original scope", arguments: [true, false])
    func orderingIntentOnly(durableScope: Bool) async throws {
        let root = try AssetExecutionFixture.root(); defer { try? FileManager.default.removeItem(at: root) }
        let plan = try await AssetExecutionFixture.plan(root: root, target: true, mixedBaseline: true)
        let store = AssetLibraryJournalStore(url: root.appendingPathComponent("journal.jsonl")), server = AssetExecutionServer(plan), binary = AssetExecutionBinary()
        let initial = try store.start(plan: plan, at: AssetExecutionFixture.now)
        let execution = AssetLibraryExecution(client: ASCClient(transport: server), binaryTransport: binary, now: { AssetExecutionFixture.now }, sleep: {})
        let placed = try await execution.execute(plan: plan, store: store,
            authorization: AssetExecutionFixture.authorization(plan, journal: initial, actions: [.uploadMedia, .createPlacements]), observeOnly: false)
        let effect = try #require(placed.pending(plan: plan)), entry = try AssetExecutionFixture.authorization(plan, journal: placed, actions: [.orderPlacements]).entries[0]
        var evidence: [String: JSONValue] = ["authorization_id": .string(entry.authorizationID),
            "authorization_sha256": .string(try CanonicalJSON.sha256(of: entry))]
        if durableScope {
            evidence["target_id"] = "target"; evidence["ordered_placement_ids"] = .array(["placement-2", "old-preview"])
        }
        let intentOnly = try store.append(plan: plan, expectedHead: placed.head, at: AssetExecutionFixture.now, kind: .intent,
            effectID: effect.id, attemptID: UUID().uuidString.lowercased(), evidence: evidence)
        // Simulate the server applying the original POST before the process
        // disappears: its local ledger has no returned progress or catch event.
        await server.loseNextResponse(for: "/v1/appAssetLibraryPlacementOrderingRequests")
        await #expect(throws: URLError.self) {
            _ = try await ASCClient(transport: server).orderAssetLibraryPlacements(localizationID: "locale",
                group: AssetExecutionFixture.group, placementIDs: ["placement-2", "old-preview"])
        }
        #expect(try store.load(plan: plan).head == intentOnly.head)
        let before = await server.history(), binaryBefore = await binary.bytes()
        let result = try await execution.execute(plan: plan, store: store, authorization: nil, observeOnly: true)
        let completed = try #require(result.completed(effect.id))
        #expect(result.finished && completed.attemptID == intentOnly.intent(effect.id)?.attemptID)
        #expect(completed.evidence["resource_id"] == nil)
        #expect(completed.evidence["target_id"] == .string("target"))
        #expect(completed.evidence["ordered_placement_ids"] == .array(["placement-2", "old-preview"]))
        #expect(result.events.prefix(intentOnly.events.count) == intentOnly.events[...])
        #expect(await server.history().dropFirst(before.count).allSatisfy { $0.method == "GET" })
        #expect(await binary.bytes() == binaryBefore)
    }

    @Test("reservation or placement response loss never guesses a new resource ID", arguments: ["upload", "placement"])
    func creationResponseLoss(stage: String) async throws {
        let root = try AssetExecutionFixture.root(); defer { try? FileManager.default.removeItem(at: root) }
        let plan = try await AssetExecutionFixture.plan(root: root, target: stage == "placement")
        let store = AssetLibraryJournalStore(url: root.appendingPathComponent("journal.jsonl")), server = AssetExecutionServer(plan), binary = AssetExecutionBinary()
        let initial = try store.start(plan: plan, at: AssetExecutionFixture.now)
        let execution = AssetLibraryExecution(client: ASCClient(transport: server), binaryTransport: binary, now: { AssetExecutionFixture.now }, sleep: {})
        let path = stage == "upload" ? "/v1/appAssetLibraryImages" : "/v1/appAssetLibraryPlacements"
        let grant = try AssetExecutionFixture.authorization(plan, journal: initial,
            actions: stage == "upload" ? [.uploadMedia] : AssetLibraryAction.allCases)
        await server.loseNextResponse(for: path)
        await #expect(throws: OpsError.self) {
            _ = try await execution.execute(plan: plan, store: store, authorization: grant, observeOnly: false)
        }
        let unknown = try store.load(plan: plan), effect = try #require(unknown.pending(plan: plan))
        #expect(effect.action == (stage == "upload" ? .uploadMedia : .createPlacements))
        #expect(unknown.status(plan: plan) == "unknown" && unknown.evidence(effect.id)["resource_id"] == nil)
        #expect(await server.history().filter { $0.method == "POST" && $0.path == path }.count == 1)
        let before = await server.history(), binaryBefore = await binary.bytes()
        let result = try await execution.execute(plan: plan, store: store, authorization: nil, observeOnly: true)
        #expect(result.head == unknown.head && result.completed(effect.id) == nil)
        #expect(await server.history().dropFirst(before.count).allSatisfy { $0.method == "GET" && $0.path == "/v1/apps/app/assetLibrary" })
        #expect(await binary.bytes() == binaryBefore)
    }

    @Test("upload, placement and mixed-type ordering each require their own grant")
    func exactStages() async throws {
        let root = try AssetExecutionFixture.root(); defer { try? FileManager.default.removeItem(at: root) }
        let plan = try await AssetExecutionFixture.plan(root: root, target: true, mixedBaseline: true)
        let store = AssetLibraryJournalStore(url: root.appendingPathComponent("journal.jsonl"))
        let initial = try store.start(plan: plan, at: AssetExecutionFixture.now)
        let server = AssetExecutionServer(plan), binary = AssetExecutionBinary()
        let execution = AssetLibraryExecution(client: ASCClient(transport: server), binaryTransport: binary,
            now: { AssetExecutionFixture.now }, sleep: {})
        var journal = try await execution.execute(plan: plan, store: store,
            authorization: AssetExecutionFixture.authorization(plan, journal: initial, actions: [.uploadMedia]), observeOnly: false)
        #expect(journal.pending(plan: plan)?.action == .createPlacements)
        #expect(await server.history().filter { $0.method == "POST" && $0.path == "/v1/appAssetLibraryPlacements" }.isEmpty)
        #expect(await binary.bytes() == [try Data(contentsOf: URL(fileURLWithPath: plan.draft.files[0].path))])
        journal = try await execution.execute(plan: plan, store: store,
            authorization: AssetExecutionFixture.authorization(plan, journal: journal, actions: [.createPlacements]), observeOnly: false)
        #expect(journal.pending(plan: plan)?.action == .orderPlacements)
        #expect(await server.placementOrder() == ["old-preview", "placement-2"])
        journal = try await execution.execute(plan: plan, store: store,
            authorization: AssetExecutionFixture.authorization(plan, journal: journal, actions: [.orderPlacements]), observeOnly: false)
        #expect(journal.finished)
        #expect(await server.placementOrder() == ["placement-2", "old-preview"])
        #expect(journal.events.last?.evidence["store_visibility"] == .string("not_verified"))
    }

    @Test("custom product page and experiment treatment parents place and order through the same material lane",
          arguments: ["CUSTOM_PRODUCT_PAGES", "PRODUCT_PAGE_OPTIMIZATIONS"])
    func storePageParents(feature: String) async throws {
        let root = try AssetExecutionFixture.root(); defer { try? FileManager.default.removeItem(at: root) }
        let plan = try await AssetExecutionFixture.plan(root: root, target: true, mixedBaseline: true, feature: feature)
        let store = AssetLibraryJournalStore(url: root.appendingPathComponent("journal.jsonl"))
        let initial = try store.start(plan: plan, at: AssetExecutionFixture.now)
        let server = AssetExecutionServer(plan), binary = AssetExecutionBinary()
        let execution = AssetLibraryExecution(client: ASCClient(transport: server), binaryTransport: binary,
            now: { AssetExecutionFixture.now }, sleep: {})
        let journal = try await execution.execute(plan: plan, store: store,
            authorization: AssetExecutionFixture.authorization(plan, journal: initial, actions: AssetLibraryAction.allCases), observeOnly: false)
        #expect(journal.finished)
        #expect(await server.placementOrder() == ["placement-2", "old-preview"])
        let paths = await server.history().map(\.path)
        let parentPath = feature == "CUSTOM_PRODUCT_PAGES" ? "/v1/appCustomProductPageLocalizations/locale"
            : "/v1/appStoreVersionExperimentTreatmentLocalizations/locale"
        #expect(paths.contains(parentPath) && paths.contains(parentPath + "/placements"))
        #expect(!paths.contains { $0.hasPrefix("/v1/appStoreVersionLocalizations") || $0.hasPrefix("/v1/appStoreVersions/") })
    }

    @Test("a store-page parent that is not editable or belongs to another app blocks before any intent",
          arguments: ["CUSTOM_PRODUCT_PAGES", "PRODUCT_PAGE_OPTIMIZATIONS"], ["state", "app"])
    func storePageParentPreconditions(feature: String, drift: String) async throws {
        let root = try AssetExecutionFixture.root(); defer { try? FileManager.default.removeItem(at: root) }
        let plan = try await AssetExecutionFixture.plan(root: root, target: true, feature: feature)
        let store = AssetLibraryJournalStore(url: root.appendingPathComponent("journal.jsonl"))
        let initial = try store.start(plan: plan, at: AssetExecutionFixture.now)
        let server = AssetExecutionServer(plan), binary = AssetExecutionBinary()
        let execution = AssetLibraryExecution(client: ASCClient(transport: server), binaryTransport: binary,
            now: { AssetExecutionFixture.now }, sleep: {})
        var journal = try await execution.execute(plan: plan, store: store,
            authorization: AssetExecutionFixture.authorization(plan, journal: initial, actions: [.uploadMedia]), observeOnly: false)
        if drift == "state" { await server.setParent(state: "WAITING_FOR_REVIEW") } else { await server.setParent(app: "other-app") }
        let before = try Data(contentsOf: store.url)
        do {
            journal = try await execution.execute(plan: plan, store: store,
                authorization: AssetExecutionFixture.authorization(plan, journal: journal, actions: [.createPlacements]), observeOnly: false)
            Issue.record("A non-editable or foreign parent must block placement")
        } catch let error as OpsError { #expect(error.code == .interactionRequired) }
        #expect(try Data(contentsOf: store.url) == before)
        #expect(await server.history().filter { $0.method == "POST" && $0.path == "/v1/appAssetLibraryPlacements" }.isEmpty)
    }

    @Test("a decoded video uploads through the video resource and uploaded-only commit")
    func videoUpload() async throws {
        let root = try AssetExecutionFixture.root(); defer { try? FileManager.default.removeItem(at: root) }
        let plan = try await AssetExecutionFixture.plan(root: root, video: true)
        #expect(plan.draft.files[0].metadata.width == 16)
        #expect(plan.draft.files[0].metadata.hasAudio == false)
        let store = AssetLibraryJournalStore(url: root.appendingPathComponent("journal.jsonl")), server = AssetExecutionServer(plan)
        let journal = try store.start(plan: plan, at: AssetExecutionFixture.now)
        let result = try await AssetLibraryExecution(client: ASCClient(transport: server), binaryTransport: AssetExecutionBinary(),
            now: { AssetExecutionFixture.now }, sleep: {}).execute(plan: plan, store: store,
                authorization: AssetExecutionFixture.authorization(plan, journal: journal, actions: [.uploadMedia]), observeOnly: false)
        #expect(result.finished)
        #expect(await server.history().contains { $0.method == "PATCH" && $0.path == "/v1/appAssetLibraryVideos/asset-1" })
    }

    @Test("intact video metadata with damaged media samples fails before any durable intent or remote write")
    func corruptVideoSamples() async throws {
        let root = try AssetExecutionFixture.root(); defer { try? FileManager.default.removeItem(at: root) }
        let plan = try await AssetExecutionFixture.plan(root: root, video: true)
        let source = URL(fileURLWithPath: plan.draft.files[0].path)
        var bytes = try Data(contentsOf: source), offset = 0, changed = false
        while offset + 8 <= bytes.count {
            let size = bytes[offset..<(offset + 4)].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
            let type = String(data: bytes[(offset + 4)..<(offset + 8)], encoding: .ascii)
            let header = size == 1 ? 16 : 8
            let length = size == 1 && offset + 16 <= bytes.count
                ? bytes[(offset + 8)..<(offset + 16)].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) } : size
            guard length >= header, length <= bytes.count - offset else { break }
            if type == "mdat" {
                let range = (offset + header)..<(offset + Int(length))
                bytes.replaceSubrange(range, with: Data(repeating: 0, count: range.count)); changed = true
            }
            offset += Int(length)
        }
        #expect(changed); try bytes.write(to: source)
        await #expect(throws: OpsError.self) {
            _ = try await AssetLibraryPreparation.prepare(reference: plan.draft.reference,
                selection: plan.draft.files[0].selection, mediaType: "VIDEO", category: "APP_SCREENSHOTS_AND_PREVIEWS",
                specID: "tiny-video", paths: [source.path])
        }
        let store = AssetLibraryJournalStore(url: root.appendingPathComponent("journal.jsonl")), server = AssetExecutionServer(plan)
        let initial = try store.start(plan: plan, at: AssetExecutionFixture.now)
        await #expect(throws: OpsError.self) {
            _ = try await AssetLibraryExecution(client: ASCClient(transport: server), binaryTransport: AssetExecutionBinary(),
                now: { AssetExecutionFixture.now }, sleep: {}).execute(plan: plan, store: store,
                    authorization: AssetExecutionFixture.authorization(plan, journal: initial, actions: [.uploadMedia]), observeOnly: false)
        }
        #expect(try store.load(plan: plan).head == initial.head)
        #expect(await server.history().allSatisfy { $0.method == "GET" })
    }

    @Test("an audio-required specification accepts only a completely decoded audiovisual snapshot")
    func decodedAudioVideo() async throws {
        let root = try AssetExecutionFixture.root(); defer { try? FileManager.default.removeItem(at: root) }
        let source = try await AssetExecutionFixture.video(root, withAudio: true)
        var attributes = try AssetExecutionFixture.reference().attributes
        var specs = AssetLibraryReference.objects(attributes["videoSpecs"])
        specs[0]["audioRequired"] = .bool(true); attributes["videoSpecs"] = .array(specs.map(JSONValue.object))
        let files = try await AssetLibraryPreparation.prepare(reference: .init(id: "ref", attributes: attributes),
            selection: AssetExecutionFixture.selection(video: true), mediaType: "VIDEO",
            category: "APP_SCREENSHOTS_AND_PREVIEWS", specID: nil, paths: [source.path])
        #expect(files[0].metadata.hasAudio == true && files[0].specID == "tiny-video")
    }

    @Test("expiry after reservation prevents all signed-binary and commit writes")
    func expiresDuringReserve() async throws {
        let root = try AssetExecutionFixture.root(); defer { try? FileManager.default.removeItem(at: root) }
        let plan = try await AssetExecutionFixture.plan(root: root), clock = AssetExecutionClock()
        let store = AssetLibraryJournalStore(url: root.appendingPathComponent("journal.jsonl")), server = AssetExecutionServer(plan), binary = AssetExecutionBinary()
        let journal = try store.start(plan: plan, at: clock.now())
        await server.setHook { if $0.method == "POST" { clock.advance(2) } }
        await #expect(throws: OpsError.self) {
            _ = try await AssetLibraryExecution(client: ASCClient(transport: server), binaryTransport: binary, now: { clock.now() }, sleep: {})
                .execute(plan: plan, store: store, authorization: AssetExecutionFixture.authorization(plan, journal: journal, actions: [.uploadMedia], expires: 1), observeOnly: false)
        }
        #expect(await binary.bytes().isEmpty)
        #expect(await server.history().filter { $0.method == "PATCH" }.isEmpty)
        let unknown = try store.load(plan: plan)
        #expect(unknown.status(plan: plan) == "unknown")
        #expect(unknown.evidence(plan.effects[0].id)["resource_id"] == .string("asset-1"))
    }

    @Test("expiry during binary upload prevents commit")
    func expiresDuringBinary() async throws {
        let root = try AssetExecutionFixture.root(); defer { try? FileManager.default.removeItem(at: root) }
        let plan = try await AssetExecutionFixture.plan(root: root), clock = AssetExecutionClock()
        let store = AssetLibraryJournalStore(url: root.appendingPathComponent("journal.jsonl")), server = AssetExecutionServer(plan)
        let journal = try store.start(plan: plan, at: clock.now()), binary = AssetExecutionBinary(hook: { clock.advance(2) })
        await #expect(throws: OpsError.self) {
            _ = try await AssetLibraryExecution(client: ASCClient(transport: server), binaryTransport: binary, now: { clock.now() }, sleep: {})
                .execute(plan: plan, store: store, authorization: AssetExecutionFixture.authorization(plan, journal: journal, actions: [.uploadMedia], expires: 1), observeOnly: false)
        }
        #expect(await binary.bytes().count == 1)
        #expect(await server.history().filter { $0.method == "PATCH" }.isEmpty)
        #expect(try store.load(plan: plan).evidence(plan.effects[0].id)["bytes_sent"] == .int(plan.draft.files[0].fileSize))
    }

    /// Another process tries to cancel while the commit PATCH is in flight. The
    /// cancel is refused (it would make the in-flight write unrecordable), and
    /// the original executor records the outcome with exactly one PATCH.
    @Test("cancel is refused while a write is in flight; the write's outcome is still recorded")
    func cancelRefusedDuringCommit() async throws {
        let root = try AssetExecutionFixture.root(); defer { try? FileManager.default.removeItem(at: root) }
        let plan = try await AssetExecutionFixture.plan(root: root), store = AssetLibraryJournalStore(url: root.appendingPathComponent("journal.jsonl"))
        let journal = try store.start(plan: plan, at: AssetExecutionFixture.now), server = AssetExecutionServer(plan)
        let refused = AssetCancelProbe()
        await server.setHook { request in if request.method == "PATCH" {
            let current = try store.load(plan: plan)
            #expect(current.hasUnresolvedWrite(plan: plan))
            do {
                _ = try store.append(plan: plan, expectedHead: current.head, at: AssetExecutionFixture.now, kind: .cancelled)
            } catch { refused.mark() }
        } }
        let result = try await AssetLibraryExecution(client: ASCClient(transport: server), binaryTransport: AssetExecutionBinary(), now: { AssetExecutionFixture.now }, sleep: {})
            .execute(plan: plan, store: store, authorization: AssetExecutionFixture.authorization(plan, journal: journal, actions: [.uploadMedia]), observeOnly: false)
        #expect(refused.wasRefused)
        #expect(!result.cancelled && result.completed(plan.effects[0].id) != nil)
        #expect(await server.history().filter { $0.method == "PATCH" }.count == 1)
    }

    @Test("ambiguous processing reconciles exact recorded ID without replay despite newer refData")
    func reconcileAfterReferenceDrift() async throws {
        let root = try AssetExecutionFixture.root(); defer { try? FileManager.default.removeItem(at: root) }
        let plan = try await AssetExecutionFixture.plan(root: root, target: true), store = AssetLibraryJournalStore(url: root.appendingPathComponent("journal.jsonl"))
        let initial = try store.start(plan: plan, at: AssetExecutionFixture.now), server = AssetExecutionServer(plan)
        await server.setState("PROCESSING")
        let execution = AssetLibraryExecution(client: ASCClient(transport: server), binaryTransport: AssetExecutionBinary(), now: { AssetExecutionFixture.now }, sleep: {})
        let grant = try AssetExecutionFixture.authorization(plan, journal: initial, actions: [.uploadMedia, .createPlacements, .orderPlacements])
        let unknown = try await execution.execute(plan: plan, store: store, authorization: grant, observeOnly: false)
        #expect(unknown.status(plan: plan) == "unknown")
        let priorWrites = await server.history().filter { $0.method != "GET" }.count
        await server.driftReference(); await server.setState("COMPLETE")
        let observed = try await execution.execute(plan: plan, store: store, authorization: nil, observeOnly: true)
        #expect(observed.completed(plan.effects[0].id) != nil)
        #expect(observed.pending(plan: plan)?.action == .createPlacements)
        #expect(await server.history().filter { $0.method != "GET" }.count == priorWrites)
        await #expect(throws: OpsError.self) { _ = try await execution.execute(plan: plan, store: store, authorization: grant, observeOnly: false) }
        #expect(await server.history().filter { $0.method != "GET" }.count == priorWrites)
    }

    @Test("an ambiguous reservation with no recorded ID is never guessed or replayed")
    func noRecordedID() async throws {
        let root = try AssetExecutionFixture.root(); defer { try? FileManager.default.removeItem(at: root) }
        let plan = try await AssetExecutionFixture.plan(root: root), store = AssetLibraryJournalStore(url: root.appendingPathComponent("journal.jsonl"))
        var journal = try store.start(plan: plan, at: AssetExecutionFixture.now)
        let grant = try AssetExecutionFixture.authorization(plan, journal: journal, actions: [.uploadMedia]), entry = grant.entries[0], effect = plan.effects[0]
        journal = try store.append(plan: plan, expectedHead: journal.head, at: AssetExecutionFixture.now, kind: .intent, effectID: effect.id,
            attemptID: UUID().uuidString.lowercased(), evidence: ["authorization_id": .string(entry.authorizationID), "authorization_sha256": .string(try CanonicalJSON.sha256(of: entry))])
        let server = AssetExecutionServer(plan)
        let result = try await AssetLibraryExecution(client: ASCClient(transport: server), binaryTransport: AssetExecutionBinary(), now: { AssetExecutionFixture.now }, sleep: {})
            .execute(plan: plan, store: store, authorization: grant, observeOnly: false)
        #expect(result.head == journal.head)
        #expect(await server.history().allSatisfy { $0.method == "GET" && $0.path == "/v1/apps/app/assetLibrary" })
    }

    @Test("rejected processing stays unresolved and a later resume cannot replay its upload")
    func rejectedAsset() async throws {
        let root = try AssetExecutionFixture.root(); defer { try? FileManager.default.removeItem(at: root) }
        let plan = try await AssetExecutionFixture.plan(root: root), store = AssetLibraryJournalStore(url: root.appendingPathComponent("journal.jsonl"))
        let initial = try store.start(plan: plan, at: AssetExecutionFixture.now), server = AssetExecutionServer(plan)
        await server.setState("REJECTED")
        let grant = try AssetExecutionFixture.authorization(plan, journal: initial, actions: [.uploadMedia])
        let execution = AssetLibraryExecution(client: ASCClient(transport: server), binaryTransport: AssetExecutionBinary(), now: { AssetExecutionFixture.now }, sleep: {})
        await #expect(throws: OpsError.self) { _ = try await execution.execute(plan: plan, store: store, authorization: grant, observeOnly: false) }
        let unknown = try store.load(plan: plan)
        #expect(unknown.status(plan: plan) == "unknown")
        let writes = await server.history().filter { $0.method != "GET" }.count
        await #expect(throws: OpsError.self) { _ = try await execution.execute(plan: plan, store: store, authorization: grant, observeOnly: false) }
        #expect(await server.history().filter { $0.method != "GET" }.count == writes)
        #expect(try store.load(plan: plan).head == unknown.head)
    }

    @Test("newly created placement identity drift prevents ordering writes")
    func createdPlacementDrift() async throws {
        let root = try AssetExecutionFixture.root(); defer { try? FileManager.default.removeItem(at: root) }
        let plan = try await AssetExecutionFixture.plan(root: root, target: true), store = AssetLibraryJournalStore(url: root.appendingPathComponent("journal.jsonl"))
        let initial = try store.start(plan: plan, at: AssetExecutionFixture.now), server = AssetExecutionServer(plan)
        let execution = AssetLibraryExecution(client: ASCClient(transport: server), binaryTransport: AssetExecutionBinary(), now: { AssetExecutionFixture.now }, sleep: {})
        let placed = try await execution.execute(plan: plan, store: store, authorization: AssetExecutionFixture.authorization(plan, journal: initial, actions: [.uploadMedia, .createPlacements]), observeOnly: false)
        #expect(placed.pending(plan: plan)?.action == .orderPlacements)
        await server.replacePlacementAsset(id: "placement-1")
        await #expect(throws: OpsError.self) {
            _ = try await execution.execute(plan: plan, store: store, authorization: AssetExecutionFixture.authorization(plan, journal: placed, actions: [.orderPlacements]), observeOnly: false)
        }
        #expect(try store.load(plan: plan).head == placed.head)
        #expect(try store.load(plan: plan).intent(plan.effects.last!.id) == nil)
        #expect(await server.history().filter { $0.method == "POST" && $0.path == "/v1/appAssetLibraryPlacementOrderingRequests" }.isEmpty)
    }

    @Test("temporary parent or baseline preconditions do not poison the original run",
          arguments: ["create", "order"], ["app", "locale", "state", "baseline"])
    func parentGuard(stage: String, reason: String) async throws {
        let root = try AssetExecutionFixture.root(); defer { try? FileManager.default.removeItem(at: root) }
        let context = try await AssetExecutionFixture.pendingTarget(root: root, stage: stage)
        let effect = try #require(context.journal.pending(plan: context.plan))
        let grant = try AssetExecutionFixture.authorization(context.plan, journal: context.journal, actions: [effect.action])
        if reason == "baseline" { await context.server.setPlacementReadback("extra") }
        else { await context.server.setParent(state: reason == "state" ? "READY_FOR_SALE" : nil,
            app: reason == "app" ? "foreign-app" : nil, locale: reason == "locale" ? "zh-Hans" : nil) }
        let before = await context.server.history(), journalBytes = try Data(contentsOf: context.store.url)
        await #expect(throws: OpsError.self) {
            _ = try await context.execution.execute(plan: context.plan, store: context.store, authorization: grant, observeOnly: false)
        }
        let stopped = try context.store.load(plan: context.plan)
        #expect(stopped.head == context.journal.head && stopped.intent(effect.id) == nil)
        #expect(stopped.status(plan: context.plan) == "awaiting_authorization")
        #expect(try Data(contentsOf: context.store.url) == journalBytes)
        #expect(await context.server.history().dropFirst(before.count).allSatisfy { $0.method == "GET" })
        await context.server.setParent(state: "PREPARE_FOR_SUBMISSION", app: "app", locale: "en-US")
        await context.server.clearPlacementReadback()
        let resumed = try await context.execution.execute(plan: context.plan, store: context.store, authorization: grant, observeOnly: false)
        #expect(resumed.runID == context.journal.runID && resumed.completed(effect.id) != nil)
        let writePath = stage == "create" ? "/v1/appAssetLibraryPlacements" : "/v1/appAssetLibraryPlacementOrderingRequests"
        #expect(await context.server.history().dropFirst(before.count).filter { $0.method == "POST" && $0.path == writePath }.count == 1)
    }
}

private final class AssetCancelProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var refused = false
    func mark() { lock.lock(); refused = true; lock.unlock() }
    var wasRefused: Bool { lock.lock(); defer { lock.unlock() }; return refused }
}
