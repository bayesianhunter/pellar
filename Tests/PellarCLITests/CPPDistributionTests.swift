import Foundation
import PellarASC
import PellarCore
import PellarExecution
import Testing
@testable import PellarCLI

actor CPPWire: ASCTransporting {
    static let uuid = "12345678-1234-4abc-a001-123456789abc"
    let locale: String
    var current = ["keep"]
    var secondary: [String]?
    var peerKeywords = ["keep", "shared"]
    var reads = [String]()
    var visible = true
    var state = "APPROVED"
    var owner = "88"
    var pageURL: String? = "https://apps.apple.com/app/id88?ppid=" + CPPWire.uuid
    var timeout = false
    var writes = [String]()
    var versions = ["live"]
    var sourceOwner = "live"
    func setVersions(_ ids: [String], sourceOwner: String = "live") {
        versions = ids
        self.sourceOwner = sourceOwner
    }
    init(locale: String = "en-US") { self.locale = locale }
    var secondaryPromotion: String? = "Quick capture"
    var approvedKeywords = ["keep", "fast", "shared"]
    /// The exact IDs of every keyword write. String and JSONValue equality accept other Unicode spellings.
    var sentKeywords = [String]()
    var undated = Set<String>()
    var created = [String: String]()
    var dropsHiddenURL = false
    /// Nil omits the attribute, which is not the same as Apple's explicit null.
    var deepLink: JSONValue?
    func setURL(_ url: String?) { pageURL = url }
    func setSecondaryPromotion(_ text: String?) { secondaryPromotion = text }
    func setApproved(_ keys: [String]) { approvedKeywords = keys }
    func setUndated(_ ids: Set<String>) { undated = ids }
    func setCreated(_ dates: [String: String]) { created = dates }
    func dropURLWhenHidden() { dropsHiddenURL = true }
    func setDeepLink(_ link: JSONValue?) { deepLink = link }
    var offline = false
    func setOffline(_ value: Bool) { offline = value }
    func setCurrent(_ keys: [String]) { current = keys }
    func setSecondary(_ keys: [String]?) { secondary = keys }
    func setPeer(_ keys: [String]) { peerKeywords = keys }
    func set(state: String = "APPROVED", visible: Bool = true, owner: String = "88", timeout: Bool = false) {
        self.state = state
        self.visible = visible
        self.owner = owner
        self.timeout = timeout
    }

    func send(_ request: ASCRequest) async throws -> ASCResponse {
        func response(_ value: JSONValue) throws -> ASCResponse {
            .init(statusCode: 200, body: try CanonicalJSON.data(for: ["data": value] as JSONValue))
        }
        func keywordList(_ keys: [String]) throws -> ASCResponse {
            try response(.array(keys.map { ["type": "appKeywords", "id": .string($0)] }))
        }
        func page(_ id: String) -> JSONValue {
            var attributes: AdsFields = ["visible": .bool(visible), "name": "Fast notes"]
            attributes["url"] = dropsHiddenURL && !visible ? .null : pageURL.map(JSONValue.string)
            return ["id": .string(id), "type": "appCustomProductPages",
             "attributes": .object(attributes),
             "relationships": ["app": ["data": ["type": "apps", "id": .string(owner)]]]]
        }
        let path = request.path
        if request.method != "GET" {
            let body = try CanonicalJSON.value(from: #require(request.body))
            writes.append(request.method + " " + path)
            if request.method == "PATCH" {
                #expect(path == "/v1/appCustomProductPages/page")
                #expect(body == ["data": ["type": "appCustomProductPages", "id": "page", "attributes": ["visible": .bool(!visible)]]])
                visible.toggle()
                if timeout { throw URLError(.timedOut) }
                return try response(page("page"))
            }
            try #require(path == "/v1/appCustomProductPageLocalizations/loc/relationships/searchKeywords")
            let rows = try #require(body[ads: "data"].adsArray)
            let ids = try rows.map { try #require($0[ads: "id"].adsString) }
            #expect(!ids.isEmpty && rows == ids.map { ["type": "appKeywords", "id": .string($0)] })
            sentKeywords += ids
            if request.method == "POST" { current += ids }
            else {
                #expect(request.method == "DELETE")
                current.removeAll(where: ids.contains)
            }
            if timeout { throw URLError(.timedOut) }
            return .init(statusCode: 204, body: Data())
        }
        reads.append(path)
        if offline { throw URLError(.notConnectedToInternet) }
        switch path {
        case "/v1/appCustomProductPages/page": return try response(page("page"))
        case "/v1/apps/88/appCustomProductPages": return try response([page("page"), page("peer")])
        case "/v1/appCustomProductPages/page/appCustomProductPageVersions", "/v1/appCustomProductPages/peer/appCustomProductPageVersions":
            let peer = path.contains("/peer/")
            var attributes: AdsFields = ["state": .string(state)]
            attributes["deepLink"] = deepLink
            return try response([["id": peer ? "v2" : "v", "type": "appCustomProductPageVersions", "attributes": .object(attributes),
                                  "relationships": ["appCustomProductPage": ["data": ["id": peer ? "peer" : "page", "type": "appCustomProductPages"]]]]])
        case "/v1/appCustomProductPageVersions/v/appCustomProductPageLocalizations", "/v1/appCustomProductPageVersions/v2/appCustomProductPageLocalizations":
            let peer = path.contains("/v2/")
            func localization(_ id: String, _ language: String, _ promotion: String? = "Quick capture") -> JSONValue {
                ["id": .string(id), "type": "appCustomProductPageLocalizations",
                 "attributes": ["locale": .string(language), "promotionalText": promotion.map(JSONValue.string) ?? .null],
                 "relationships": ["appCustomProductPageVersion": ["data": ["id": peer ? "v2" : "v", "type": "appCustomProductPageVersions"]]]]
            }
            var rows = [localization(peer ? "loc2" : "loc", locale)]
            if secondary != nil && !peer { rows.append(localization("fr", "fr-FR", secondaryPromotion)) }
            return try response(.array(rows))
        case "/v1/apps/88/appStoreVersions":
            return try response(.array(versions.map { id in
                ["id": .string(id), "type": "appStoreVersions",
                 "attributes": ["platform": "IOS", "appVersionState": id == "draft" ? "PREPARE_FOR_SUBMISSION" : "READY_FOR_DISTRIBUTION",
                                "createdDate": undated.contains(id) ? .null
                                    : .string(created[id] ?? (id == "other" ? "2026-02-01T00:00:00Z" : "2026-01-01T00:00:00Z"))],
                 "relationships": ["app": ["data": ["id": id == "foreign" ? "89" : "88", "type": "apps"]]]]
            }))
        case "/v1/appStoreVersions/live/appStoreVersionLocalizations":
            #expect(request.query["include"] == "appStoreVersion")
            return try response([["id": "en", "type": "appStoreVersionLocalizations", "attributes": ["locale": "en-US", "keywords": "keep,fast,shared,Notes"],
                                  "relationships": ["appStoreVersion": ["data": ["id": .string(sourceOwner), "type": "appStoreVersions"]]]]])
        case "/v1/appStoreVersions/other/appStoreVersionLocalizations":
            return try response([["id": "en3", "type": "appStoreVersionLocalizations", "attributes": ["locale": "en-US", "keywords": "keep,later"],
                                  "relationships": ["appStoreVersion": ["data": ["id": "other", "type": "appStoreVersions"]]]]])
        case "/v1/appStoreVersions/draft/appStoreVersionLocalizations":
            return try response([["id": "en2", "type": "appStoreVersionLocalizations", "attributes": ["locale": "en-US", "keywords": "keep，new"],
                                  "relationships": ["appStoreVersion": ["data": ["id": "draft", "type": "appStoreVersions"]]]],
                                 ["id": "fr2", "type": "appStoreVersionLocalizations", "attributes": ["locale": "fr-FR", "keywords": "missing"],
                                  "relationships": ["appStoreVersion": ["data": ["id": "draft", "type": "appStoreVersions"]]]]])
        case "/v1/apps/88/searchKeywords":
            #expect(request.query["filter[locale]"] == "en-US" && request.query["filter[platform]"] == "IOS")
            return try keywordList(approvedKeywords + ["draft"])
        case "/v1/appStoreVersionLocalizations/en/searchKeywords": return try keywordList(approvedKeywords)
        case "/v1/appCustomProductPageLocalizations/loc/searchKeywords": return try keywordList(current)
        case "/v1/appCustomProductPageLocalizations/loc2/searchKeywords": return try keywordList(peerKeywords)
        case "/v1/appCustomProductPageLocalizations/fr/searchKeywords": return try keywordList(try #require(secondary))
        default: throw URLError(.unsupportedURL)
        }
    }
}

@Suite("Approved page distribution")
struct CPPDistributionTests {
    @Test("Exact terms route to binding, a pending version or a release plan without guessing IDs")
    func termEligibility() async throws {
        let wire = CPPWire()
        await wire.setVersions(["live", "draft", "other"])
        func inspect(_ args: [String]) async throws -> Envelope {
            let lines = OutputLines()
            let base = ["custom-product-pages", "distribution", "--app", "88", "--locale", "en-US", "--json"]
            await ASCOverrides.$environment.withValue(["HOME": "/nonexistent", "ASC_KEY_KIND": "individual", "ASC_KEY_ID": "SYNTHKEY01"]) {
                await ASCOverrides.$transport.withValue(wire) {
                    _ = await CLIRunner.run(root: PellarCommand.self, toolName: "pellar", arguments: base + args,
                                            channels: .init(out: lines.append, err: { _ in }))
                }
            }
            return try lines.envelope()
        }
        let terms = ["fast", "Notes", "new", "missing", "notes", "later"]
        let result = try await inspect(["--source-version-id", "live"] + terms.flatMap { ["--term", $0] })
        let rows = try #require(result.data?[ads: "termEligibility"].adsArray)
        #expect(rows.map { $0[ads: "term"] } == terms.map(JSONValue.string))
        #expect(rows.map { $0[ads: "status"] } == ["bindable", "not_offered", "pending_version", "absent", "absent", "newer_source"])
        #expect(rows.map { $0[ads: "keywordID"] } == ["fast", .null, .null, .null, .null, .null])
        #expect(rows[5][ads: "newerSources"] == ["other"])
        #expect(rows[4][ads: "next"].adsString?.contains("existing spelling Notes") == true)
        #expect(result.data?[ads: "newerSourceVersions"].adsArray?.map { $0[ads: "id"] } == ["other"])
        for row in rows {
            guard case .object(let fields) = row else { Issue.record("Expected an object"); continue }
            #expect(fields.keys.contains("keywordID"))
        }
        #expect(rows.map { $0[ads: "inSourceKeywordField"] } == [true, true, false, false, false, false])
        #expect(rows[2][ads: "pendingVersions"] == ["draft"])
        #expect(rows[4][ads: "otherSpellings"] == ["Notes"])
        #expect(rows[3][ads: "next"].adsString?.contains("appStore.localizations.en-US.keywords") == true)
        #expect(result.data?[ads: "keywordSource"][ads: "keywordField"] == "keep,fast,shared,Notes")
        #expect(result.data?[ads: "pendingVersions"].adsArray?.map { $0[ads: "state"] } == ["PREPARE_FOR_SUBMISSION"])
        #expect(result.data?[ads: "remoteWrites"] == false)
        #expect(await wire.writes.isEmpty)
        #expect(await wire.reads.allSatisfy { !$0.contains("CustomProductPage") })
        for args in [["--term", "a,b"], ["--term", " fast"], ["--term", "fast", "--term", "fast"],
                     ["--term", "fast", "--page", "page"]] {
            #expect(try await !inspect(args).ok)
        }
    }

    @Test("A matching ID is reported as ASC returned it, and missing fields are explicit nulls")
    func termEncoding() throws {
        let decomposed = "cafe\u{301}"
        let rows = try CPPKeywordEligibility.classify(terms: ["caf\u{e9}"], locale: "fr-FR", approved: [decomposed],
                                                      sourceVersion: "v", sourceField: decomposed, pending: [])
        #expect(rows.first?.status == .bindable)
        #expect(rows.first?.keywordID?.unicodeScalars.elementsEqual(decomposed.unicodeScalars) == true)
        let version = CPPKeywordEligibility.Version(id: "v", versionString: nil, state: "IN_REVIEW", keywords: nil)
        let json = try #require(String(data: JSONEncoder().encode(version), encoding: .utf8))
        #expect(json.contains(#""keywords":null"#) && json.contains(#""versionString":null"#))
    }

    @Test func sourceInspectionWithoutPage() async throws {
        let wire = CPPWire()
        await wire.setVersions(["other", "live", "draft"])
        func inspect(_ args: [String]) async throws -> Envelope {
            let lines = OutputLines()
            let base = ["custom-product-pages", "distribution", "--app", "88", "--locale", "en-US", "--json"]
            await ASCOverrides.$environment.withValue(["HOME": "/nonexistent", "ASC_KEY_KIND": "individual", "ASC_KEY_ID": "SYNTHKEY01"]) {
                await ASCOverrides.$transport.withValue(wire) {
                    _ = await CLIRunner.run(root: PellarCommand.self, toolName: "pellar", arguments: base + args,
                                            channels: .init(out: lines.append, err: { _ in }))
                }
            }
            return try lines.envelope()
        }
        let ambiguous = try await inspect([])
        // Newest createdDate first, never by ID or list order.
        #expect(ambiguous.error?.details?[ads: "sourceVersions"].adsArray?.map { $0[ads: "id"] } == ["other", "live"])
        let selection = ["--source-version-id", "live"]
        let selected = try await inspect(selection)
        #expect(selected.data?[ads: "keywordSource"][ads: "approved"] == ["fast", "keep", "shared"])
        #expect(selected.data?[ads: "remoteWrites"] == false)
        #expect(await wire.reads.allSatisfy { !$0.contains("CustomProductPage") })
        for args in [["--source-version-id", "draft"], ["--source-version-id", "missing"],
                     ["--action", "add", "--keyword", "fast"], ["--page", "page", "--action", "hide"] + selection] {
            #expect(try await !inspect(args).ok)
        }
        for ids in [["foreign", "live"], ["live", "live"]] {
            await wire.setVersions(ids)
            #expect(try await !inspect(selection).ok)
        }
        await wire.setVersions(["live"], sourceOwner: "other")
        #expect(try await !inspect(selection).ok)
        #expect(await wire.writes.isEmpty)
    }

    private func distribution(_ wire: CPPWire, root: URL, _ action: [String], exit: Int32 = 0) async throws -> JSONValue {
        let out = OutputLines(), err = OutputLines()
        let env = ["HOME": root.path, "ASC_KEY_KIND": "individual", "ASC_KEY_ID": "SYNTHKEY01"]
        let args = ["custom-product-pages", "distribution", "--app", "88", "--page", "page", "--locale", "en-US", "--json"]
        let code = await ASCOverrides.$environment.withValue(env) {
            await ASCOverrides.$transport.withValue(wire) {
                await CLIRunner.run(root: PellarCommand.self, toolName: "pellar", arguments: args + action,
                                    channels: .init(out: { out.append($0) }, err: { err.append($0) }))
            }
        }
        try #require(code == exit, "\(out.text)")
        return try out.envelope().data ?? .null
    }

    @Test("Keyword and visibility grants are customer-visible and preview the exact change",
          arguments: [("add", ["--keyword", "fast"], #"["keep"] -> ["fast", "keep"]"#),
                      ("remove", ["--keyword", "keep"], #"["keep"] -> []"#),
                      ("hide", [], "visible true -> false for ALL locales"),
                      ("show", [], #"visible false -> true for ALL locales, shared links, search and ads. Copy and search links in effect once visible: en-US localization=loc promo="Quick capture" keywords=["keep"]"#)])
    func grantTemplatePreview(verb: String, keywords: [String], expected: String) async throws {
        let wire = CPPWire()
        if verb == "show" { await wire.set(visible: false) }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent(verb)
        _ = try await distribution(wire, root: root, ["--action", verb, "--output", file.path] + keywords)
        let plan = try ProductPageFiles.readPlan(file)
        let journal = file.appendingPathExtension("jsonl")
        _ = try ProductPageJournalStore(url: journal).start(plan: plan, at: Date())
        let action = try #require(plan.draft.operations.first?.action)
        let out = OutputLines()
        let code = await ASCOverrides.$environment.withValue(["HOME": root.path]) {
            await CLIRunner.run(root: PellarCommand.self, toolName: "pellar",
                                arguments: ["product-pages", "plan", "authorization-template", "--plan", file.path,
                                            "--journal", journal.path, "--action", action.rawValue, "--json"],
                                channels: .init(out: { out.append($0) }, err: { _ in }))
        }
        try #require(code == 0, "\(out.text)")
        let template = try #require(try out.envelope().data)
        #expect(template[ads: "customerVisible"] == true)
        #expect(template[ads: "requiresDirectConfirmation"] == true)
        let line = try #require(template[ads: "preview"].adsArray?.first?.adsString)
        #expect(line.contains(expected), "\(line)")
        #expect(line.contains("signer=\(ProductPagePreview.signer(plan.draft.operations[0].distribution!.before.identity)) "), "\(line)")
        #expect(await wire.writes.isEmpty)
    }

    @Test("A visibility timeout reconciles the page without a second PATCH, even with a valid grant",
          arguments: ["hide", "show"])
    func visibilityTimeout(verb: String) async throws {
        let wire = CPPWire()
        let original = verb == "hide"
        await wire.set(visible: original)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent(verb)
        _ = try await distribution(wire, root: root, ["--action", verb, "--output", file.path])
        let plan = try ProductPageFiles.readPlan(file)
        let store = ProductPageJournalStore(url: file.appendingPathExtension("jsonl"))
        let now = Date()
        let journal = try store.start(plan: plan, at: now)
        let action = try #require(plan.draft.operations.first?.action)
        let grant = ProductPageAuthorization(planHash: plan.planHash, runID: journal.runID, entries: [
            .init(authorizationID: "synthetic", action: action, confirmationText: "Confirm this synthetic scope",
                  authorizedAt: ISO8601DateFormatter().string(from: now.addingTimeInterval(-10)),
                  expiresAt: ISO8601DateFormatter().string(from: now.addingTimeInterval(300)),
                  scopeSHA256: try ProductPageAuthorization.scope(plan: plan, action: action))])
        let execution = ProductPageExecution(client: ASCClient(transport: wire), sleep: {},
                                             identity: .individual(keyID: "SYNTHKEY01"))
        await wire.set(visible: original, timeout: true)
        await #expect(throws: OpsError.self) { try await execution.execute(plan: plan, store: store, authorization: grant, observeOnly: false) }
        #expect(await wire.writes.count == 1)
        // Apple has not applied the switch yet: neither reconcile nor a resume with the grant may resend it.
        await wire.set(visible: original)
        #expect(try await execution.execute(plan: plan, store: store, authorization: nil, observeOnly: true).status(plan: plan) == "unknown")
        _ = try? await execution.execute(plan: plan, store: store, authorization: grant, observeOnly: false)
        #expect(try store.load(plan: plan).status(plan: plan) == "unknown")
        #expect(await wire.writes.count == 1)
        await wire.set(visible: !original)
        let recovered = try await execution.execute(plan: plan, store: store, authorization: nil, observeOnly: true)
        #expect(recovered.status(plan: plan) == "complete")
        #expect(await wire.writes.count == 1)
    }

    @Test("An unverified link can be inspected and hidden but cannot be shared or published",
          arguments: [nil, "id99?ppid=" + CPPWire.uuid, "id88", "id88?ppid=" + CPPWire.uuid + "&ppid=" + CPPWire.uuid])
    func invalidShareLink(suffix: String?) async throws {
        let wire = CPPWire()
        await wire.setURL(suffix.map { "https://apps.apple.com/app/" + $0 })
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let state = try await distribution(wire, root: root, [])
        #expect(state[ads: "approvedPage"][ads: "visible"] == true)
        #expect(state[ads: "publicPageID"] == .null)
        #expect(state[ads: "shareLinkEnabled"] == false)
        let hide = try await distribution(wire, root: root, ["--action", "hide", "--output", root.appendingPathComponent("hide").path])
        #expect(hide[ads: "proposed"][ads: "visible"] == false)
        if suffix == nil {
            #expect(hide[ads: "proposed"][ads: "url"] == .null)
            await wire.set(owner: "89")
            _ = try await distribution(wire, root: root, ["--action", "hide"], exit: 80)
        }
        await wire.set(visible: false)
        let path = root.appendingPathComponent("show").path
        _ = try await distribution(wire, root: root, ["--action", "show", "--output", path], exit: 80)
        #expect(!FileManager.default.fileExists(atPath: path))
        #expect(await wire.writes.isEmpty)
    }

    @Test func exactRelationshipsAndVisibility() async throws {
        let wire = CPPWire()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let client = ASCClient(transport: wire)
        let identity = APICredentialIdentity.individual(keyID: "SYNTHKEY01")
        let execution = ProductPageExecution(client: client, sleep: {}, identity: identity)
        let initial = try await distribution(wire, root: root, [])
        #expect(initial[ads: "shareLinkEnabled"] == true)
        #expect(initial[ads: "publicPageID"] == .string(CPPWire.uuid))
        #expect(initial[ads: "availableToAdd"] == ["fast"])
        #expect(initial[ads: "singleAdditionConflicts"] == ["shared": ["peer"]])
        #expect(initial[ads: "currentConflicts"] == [])
        #expect(initial[ads: "searchExposureVerified"] == false)
        let before = try await client.distribution(app: "88", page: "page", locale: "en-US", identity: identity, scope: .keywords)
        let combined = try CPPChange(before: before, keywords: ["shared", "fast"], visible: nil).result(.addPageKeywords)
        #expect(combined.current == ["fast", "keep", "shared"])
        for delta in [["shared"], ["draft"], ["fast", "fast"], ["keep"]] {
            #expect(throws: OpsError.self) { try CPPChange(before: before, keywords: delta, visible: nil).result(.addPageKeywords) }
        }
        for verb in ["add", "remove", "hide", "show"] {
            if verb == "hide" { await wire.setURL(nil) }
            if verb == "show" {
                await wire.setURL("https://apps.apple.com/app/id88?ppid=" + CPPWire.uuid)
                await wire.setSecondary(["quick"])
            }
            let readStart = await wire.reads.count
            let file = root.appendingPathComponent(verb)
            let args = ["--action", verb, "--output", file.path] + (["add", "remove"].contains(verb) ? ["--keyword", "fast"] : [])
            if verb == "add" { await wire.setVersions(["other", "live"]) }
            let preview = try await distribution(wire, root: root, args + (verb == "add" ? ["--source-version-id", "live"] : []))
            let plan = try ProductPageFiles.readPlan(file)
            let store = ProductPageJournalStore(url: file.appendingPathExtension("jsonl"))
            let now = Date()
            let journal = try store.start(plan: plan, at: now)
            let action = plan.draft.operations[0].action
            let grant = ProductPageAuthorization(planHash: plan.planHash, runID: journal.runID, entries: [
                .init(authorizationID: "synthetic", action: action, confirmationText: "Confirm this synthetic scope",
                      authorizedAt: ISO8601DateFormatter().string(from: now.addingTimeInterval(-10)),
                      expiresAt: ISO8601DateFormatter().string(from: now.addingTimeInterval(300)),
                      scopeSHA256: try ProductPageAuthorization.scope(plan: plan, action: action))])
            if verb == "add" {
                #expect(plan.draft.operations.first?.distribution?.before.sourceCandidates == ["live", "other"])
                await wire.setVersions(["live", "changed"])
                await #expect(throws: OpsError.self) { try await execution.execute(plan: plan, store: store, authorization: grant, observeOnly: false) }
                await wire.setVersions(["live", "other"])
                let other = ProductPageExecution(client: client, identity: .individual(keyID: "OTHER"))
                await #expect(throws: OpsError.self) { try await other.execute(plan: plan, store: store, authorization: grant, observeOnly: false) }
                await wire.set(visible: false)
                await #expect(throws: OpsError.self) { try await execution.execute(plan: plan, store: store, authorization: grant, observeOnly: false) }
                await wire.set()
                await wire.setPeer(["fast", "keep"])
                await #expect(throws: OpsError.self) { try await execution.execute(plan: plan, store: store, authorization: grant, observeOnly: false) }
                #expect(await wire.writes.isEmpty)
                await wire.setPeer(["keep", "shared"])
                await wire.set(timeout: true)
                await #expect(throws: OpsError.self) { try await execution.execute(plan: plan, store: store, authorization: grant, observeOnly: false) }
                await wire.set()
                await wire.setPeer(["shared"])
                await wire.setCurrent(["fast"])
                let recoveryStart = await wire.reads.count
                let incomplete = try await execution.execute(plan: plan, store: store, authorization: nil, observeOnly: true)
                #expect(incomplete.status(plan: plan) == "unknown")
                // A still-valid grant must not turn an unknown write into a second POST.
                _ = try? await execution.execute(plan: plan, store: store, authorization: grant, observeOnly: false)
                #expect(try store.load(plan: plan).status(plan: plan) == "unknown")
                #expect(await wire.writes.count == 1)
                await wire.setCurrent(["keep", "fast"])
                let recovered = try await execution.execute(plan: plan, store: store, authorization: nil, observeOnly: true)
                #expect(recovered.status(plan: plan) == "complete")
                #expect(await wire.reads.dropFirst(recoveryStart).allSatisfy { !$0.contains("/peer/") && !$0.contains("/apps/") })
                #expect(await wire.writes.count == 1)
                await wire.setVersions(["live"])
            }
            if verb == "remove" {
                await wire.set(timeout: true)
                await #expect(throws: OpsError.self) { try await execution.execute(plan: plan, store: store, authorization: grant, observeOnly: false) }
                await wire.set()
                await wire.setCurrent(["fast", "keep"])
                // Apple has not applied the removal yet: neither reconcile nor a valid grant may send a second DELETE.
                #expect(try await execution.execute(plan: plan, store: store, authorization: nil, observeOnly: true).status(plan: plan) == "unknown")
                _ = try? await execution.execute(plan: plan, store: store, authorization: grant, observeOnly: false)
                #expect(try store.load(plan: plan).status(plan: plan) == "unknown")
                #expect(await wire.writes.count == 2)
                await wire.setCurrent(["keep"])
                #expect(try await execution.execute(plan: plan, store: store, authorization: nil, observeOnly: true).status(plan: plan) == "complete")
                #expect(await wire.writes.count == 2)
            }
            if verb == "show" {
                #expect(preview[ads: "shareLinkEnabled"] == false)
                let original = await wire.pageURL
                await wire.setURL("https://apps.apple.com/app/id99?ppid=" + CPPWire.uuid)
                await #expect(throws: OpsError.self) { try await execution.execute(plan: plan, store: store, authorization: grant, observeOnly: false) }
                await wire.setURL(original)
                let locales = preview[ads: "proposed"][ads: "publication"]
                #expect(locales[ads: "en-US"] == ["localization": "loc", "promotionalText": "Quick capture", "keywords": ["keep"]])
                #expect(locales[ads: "fr-FR"] == ["localization": "fr", "promotionalText": "Quick capture", "keywords": ["quick"]])
                await wire.setCurrent(["fast"])
                await #expect(throws: OpsError.self) { try await execution.execute(plan: plan, store: store, authorization: grant, observeOnly: false) }
                await wire.setCurrent(["keep"])
                for changed in [["autre"], nil] {
                    await wire.setSecondary(changed)
                    await #expect(throws: OpsError.self) { try await execution.execute(plan: plan, store: store, authorization: grant, observeOnly: false) }
                }
                #expect(await wire.visible == false)
                #expect(await wire.writes.count == 3)
                await wire.setSecondary(["quick"])
            }
            let done = try await execution.execute(plan: plan, store: store, authorization: grant, observeOnly: false)
            #expect(done.status(plan: plan) == "complete")
            #expect(done.events.first(where: { $0.kind == .completed })?.evidence["distribution"] == preview[ads: "proposed"])
            _ = try await execution.execute(plan: plan, store: store, authorization: grant, observeOnly: false)
            #expect(await wire.current == (verb == "add" ? ["keep", "fast"] : ["keep"]))
            #expect(await wire.visible == (verb != "hide"))
            if verb == "hide" { #expect(await wire.reads.dropFirst(readStart).allSatisfy { !$0.contains("searchKeywords") }) }
        }
        #expect(await wire.writes.count == 4)
        #expect(await wire.sentKeywords == ["fast", "fast"])
    }

    /// A sealed plan, its run and a grant valid for this one action.
    private func granted(_ file: URL) throws -> (plan: ProductPagePlan, store: ProductPageJournalStore, grant: ProductPageAuthorization) {
        let plan = try ProductPageFiles.readPlan(file)
        let store = ProductPageJournalStore(url: file.appendingPathExtension("jsonl"))
        let now = Date()
        let journal = try store.start(plan: plan, at: now)
        let action = plan.draft.operations[0].action
        let time = ISO8601DateFormatter()
        let grant = ProductPageAuthorization(planHash: plan.planHash, runID: journal.runID, entries: [
            .init(authorizationID: "synthetic", action: action, confirmationText: "Confirm this synthetic scope",
                  authorizedAt: time.string(from: now.addingTimeInterval(-10)), expiresAt: time.string(from: now.addingTimeInterval(300)),
                  scopeSHA256: try ProductPageAuthorization.scope(plan: plan, action: action))])
        return (plan, store, grant)
    }

    private func temporaryRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    @Test("Copy changed in another locale after the preview stops the page from being shown")
    func showRechecksEveryPromotion() async throws {
        let wire = CPPWire()
        await wire.set(visible: false)
        await wire.setSecondary(["quick"])
        await wire.setSecondaryPromotion("Notes rapides")
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("show")
        let preview = try await distribution(wire, root: root, ["--action", "show", "--output", file.path])
        let run = try granted(file)
        let execution = ProductPageExecution(client: ASCClient(transport: wire), sleep: {}, identity: .individual(keyID: "SYNTHKEY01"))
        for changed in ["Autre promesse", nil] {
            await wire.setSecondaryPromotion(changed)
            await #expect(throws: OpsError.self) {
                try await execution.execute(plan: run.plan, store: run.store, authorization: run.grant, observeOnly: false)
            }
        }
        #expect(await wire.writes.isEmpty)
        #expect(try run.store.load(plan: run.plan).events.count == 1)
        await wire.setSecondaryPromotion("Notes rapides")
        let done = try await execution.execute(plan: run.plan, store: run.store, authorization: run.grant, observeOnly: false)
        #expect(done.status(plan: run.plan) == "complete")
        #expect(preview[ads: "proposed"][ads: "publication"][ads: "fr-FR"][ads: "promotionalText"] == "Notes rapides")
        let line = try #require(preview[ads: "preview"].adsArray).compactMap(\.adsString).joined(separator: "\n")
        #expect(line.contains(#"fr-FR localization=fr promo="Notes rapides" keywords=["quick"]"#), "\(line)")
        #expect(line.contains(#"en-US localization=loc promo="Quick capture" keywords=["keep"]"#), "\(line)")
    }

    @Test("A hide that timed out completes when ASC stops returning the URL, and records that it is gone")
    func hiddenPageWithoutURL() async throws {
        let wire = CPPWire()
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("hide")
        let preview = try await distribution(wire, root: root, ["--action", "hide", "--output", file.path])
        #expect(preview[ads: "proposed"][ads: "url"] != .null)
        let run = try granted(file)
        let execution = ProductPageExecution(client: ASCClient(transport: wire), sleep: {}, identity: .individual(keyID: "SYNTHKEY01"))
        await wire.dropURLWhenHidden()
        await wire.set(timeout: true)
        await #expect(throws: OpsError.self) {
            try await execution.execute(plan: run.plan, store: run.store, authorization: run.grant, observeOnly: false)
        }
        await wire.set(visible: false)
        // Only a missing URL is accepted. A URL for another app or page is still a different page.
        for other in ["https://apps.apple.com/app/id99?ppid=" + CPPWire.uuid, "https://apps.apple.com/app/id88"] {
            let drifted = CPPWire()
            await drifted.set(visible: false)
            await drifted.setURL(other)
            let elsewhere = ProductPageExecution(client: ASCClient(transport: drifted), sleep: {}, identity: .individual(keyID: "SYNTHKEY01"))
            #expect(try await elsewhere.execute(plan: run.plan, store: run.store, authorization: nil, observeOnly: true).status(plan: run.plan) == "unknown")
        }
        let done = try await execution.execute(plan: run.plan, store: run.store, authorization: nil, observeOnly: true)
        #expect(done.status(plan: run.plan) == "complete")
        // The completion must also survive a fresh read of the ledger from disk.
        let saved = try ProductPageJournalStore(url: run.store.url).load(plan: run.plan)
        let evidence = saved.events.first { $0.kind == .completed }?.evidence["distribution"]
        #expect(evidence?[ads: "visible"] == false)
        #expect(evidence?.adsObject?["url"] == .null)
        #expect(await wire.writes.count == 1)
    }

    @Test("Keyword writes send the ID bytes ASC returned, never another Unicode spelling", arguments: ["add", "remove"])
    func exactKeywordBytes(verb: String) async throws {
        let decomposed = "cafe\u{301}", composed = "caf\u{e9}"
        let wire = CPPWire()
        await wire.setApproved(["keep", decomposed])
        if verb == "remove" { await wire.setCurrent(["keep", decomposed]) }
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent(verb)
        _ = try await distribution(wire, root: root, ["--action", verb, "--keyword", composed, "--output", file.path])
        let run = try granted(file)
        let execution = ProductPageExecution(client: ASCClient(transport: wire), sleep: {}, identity: .individual(keyID: "SYNTHKEY01"))
        let done = try await execution.execute(plan: run.plan, store: run.store, authorization: run.grant, observeOnly: false)
        #expect(done.status(plan: run.plan) == "complete")
        #expect(await wire.sentKeywords.map { Array($0.utf8) } == [Array(decomposed.utf8)])
        // A plan built elsewhere with other bytes is refused rather than sent.
        let action = run.plan.draft.operations[0].action
        let before = try #require(run.plan.draft.operations[0].distribution).before
        #expect(throws: OpsError.self) { try CPPChange(before: before, keywords: [composed], visible: nil).result(action) }
    }

    @Test("A keyword ID that changes its Unicode spelling after the preview is a different ID", arguments: ["add", "remove", "show"])
    func keywordSpellingDrift(verb: String) async throws {
        let decomposed = "cafe\u{301}", composed = "caf\u{e9}"
        let wire = CPPWire()
        func spell(_ id: String) async {
            if verb == "add" { await wire.setApproved(["keep", id]) }
            else if verb == "remove" { await wire.setCurrent(["keep", id]) }
            else { await wire.setSecondary([id]) }
        }
        await spell(decomposed)
        await wire.set(visible: verb != "show")
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent(verb)
        _ = try await distribution(wire, root: root, ["--action", verb, "--output", file.path] + (verb == "show" ? [] : ["--keyword", decomposed]))
        let run = try granted(file)
        let execution = ProductPageExecution(client: ASCClient(transport: wire), sleep: {}, identity: .individual(keyID: "SYNTHKEY01"))
        await spell(composed)
        await #expect(throws: OpsError.self) {
            try await execution.execute(plan: run.plan, store: run.store, authorization: run.grant, observeOnly: false)
        }
        #expect(await wire.writes.isEmpty)
        #expect(try run.store.load(plan: run.plan).events.count == 1)

        // The write lands without a response. Another spelling on readback is not the authorized result.
        await spell(decomposed)
        await wire.set(visible: verb != "show", timeout: true)
        await #expect(throws: OpsError.self) {
            try await execution.execute(plan: run.plan, store: run.store, authorization: run.grant, observeOnly: false)
        }
        func reconciled() async throws -> ProductPageJournal {
            try await execution.execute(plan: run.plan, store: run.store, authorization: nil, observeOnly: true)
        }
        if verb == "add" { await wire.setCurrent(["keep", composed]) }
        else if verb == "show" { await wire.setSecondary([composed]) }
        if verb != "remove" { #expect(try await reconciled().status(plan: run.plan) == "unknown") }
        if verb == "add" {
            // The page now links an ID that the approved source does not offer.
            let inspected = try await distribution(wire, root: root, [])
            #expect(inspected[ads: "outsideApprovedSource"].adsArray?.count == 1)
            #expect(inspected.adsObject?["searchConfigured"] == .null)
            // The ledger refuses completion evidence in the other spelling.
            let open = try run.store.load(plan: run.plan), change = try #require(run.plan.draft.operations[0].distribution)
            var record = try #require(change.evidence(.addPageKeywords).adsObject)
            record["keywords"] = .array(["keep", composed].sorted().map(JSONValue.string))
            let attempt = try #require(open.events.last { $0.kind == .intent }), sealed = try change.evidence(.addPageKeywords)
            func complete(_ distribution: JSONValue, at url: URL) throws {
                try FileManager.default.copyItem(at: run.store.url, to: url)
                try ProductPageJournalStore(url: url).append(plan: run.plan, expectedHead: open.head, at: Date(), kind: .completed,
                    effectID: attempt.effectID, attemptID: attempt.attemptID,
                    evidence: ["resource_id": .string(change.target), "observation": "matched", "distribution": distribution])
            }
            #expect(throws: OpsError.self) { try complete(.object(record), at: root.appendingPathComponent("other.jsonl")) }
            try complete(sealed, at: root.appendingPathComponent("sealed.jsonl"))
        }
        if verb == "add" { await wire.setCurrent(["keep", decomposed]) }
        else if verb == "show" { await wire.setSecondary([decomposed]) }
        let done = try await reconciled()
        #expect(done.status(plan: run.plan) == "complete")
        #expect(await wire.writes.count == 1)
        if verb == "add" {
            let recorded = done.events.first { $0.kind == .completed }?.evidence["distribution"]?[ads: "keywords"].adsArray ?? []
            #expect(recorded.compactMap(\.adsString).contains { $0.utf8.elementsEqual(decomposed.utf8) })
        }
    }

    @Test("Version choices are ordered by instant, not by date text, with unknown dates last")
    func sourceVersionOrder() async throws {
        let wire = CPPWire()
        await wire.setVersions(["undated", "b", "live", "a", "unreadable", "other", "precise"])
        await wire.setUndated(["undated"])
        await wire.setCreated(["live": "2026-01-01T00:00:00+08:00", "other": "2025-12-31T22:00:00Z", "precise": "2025-12-31T22:00:00.500Z",
                               "a": "2025-12-01T00:00:00Z", "b": "2025-12-01T08:00:00+08:00", "unreadable": "soon"])
        let lines = OutputLines()
        await ASCOverrides.$environment.withValue(["HOME": "/nonexistent", "ASC_KEY_KIND": "individual", "ASC_KEY_ID": "SYNTHKEY01"]) {
            await ASCOverrides.$transport.withValue(wire) {
                _ = await CLIRunner.run(root: PellarCommand.self, toolName: "pellar",
                    arguments: ["custom-product-pages", "distribution", "--app", "88", "--locale", "en-US", "--json"],
                    channels: .init(out: lines.append, err: { _ in }))
            }
        }
        let choices = try lines.envelope().error?.details?[ads: "sourceVersions"].adsArray
        #expect(choices?.map { $0[ads: "id"] } == ["precise", "other", "live", "a", "b", "undated", "unreadable"])
        #expect(choices?.first { $0[ads: "id"] == "live" }?[ads: "createdDate"] == "2026-01-01T00:00:00+08:00")
    }

    @Test("A version without a creation date is kept, but never called newer")
    func undatedSource() async throws {
        for undated in [Set(["other"]), ["live"]] {
            let wire = CPPWire()
            await wire.setVersions(["live", "other"])
            await wire.setUndated(undated)
            let lines = OutputLines()
            await ASCOverrides.$environment.withValue(["HOME": "/nonexistent", "ASC_KEY_KIND": "individual", "ASC_KEY_ID": "SYNTHKEY01"]) {
                await ASCOverrides.$transport.withValue(wire) {
                    _ = await CLIRunner.run(root: PellarCommand.self, toolName: "pellar",
                        arguments: ["custom-product-pages", "distribution", "--app", "88", "--locale", "en-US", "--source-version-id", "live",
                                    "--term", "later", "--json"], channels: .init(out: lines.append, err: { _ in }))
                }
            }
            let data = try #require(try lines.envelope().data)
            let row = try #require(data[ads: "termEligibility"].adsArray?.first)
            #expect(row[ads: "status"] == "unordered_source")
            #expect(row[ads: "unorderedSources"] == ["other"])
            #expect(row[ads: "newerSources"] == [])
            #expect(row[ads: "next"].adsString?.contains("newer") == false)
            #expect(row[ads: "next"].adsString?.contains("creation date") == true)
            #expect(data[ads: "newerSourceVersions"] == [])
            #expect(data[ads: "unorderedSourceVersions"].adsArray?.map { $0[ads: "id"] } == ["other"])
        }
    }

    @Test("A write routed to another key stops before the run records an attempt", arguments: ["hide", "show", "add", "remove"])
    func conflictingWriteRoute(verb: String) async throws {
        let operation = switch verb {
        case "add": "appCustomProductPageLocalizations_searchKeywords_createToManyRelationship"
        case "remove": "appCustomProductPageLocalizations_searchKeywords_deleteToManyRelationship"
        default: "appCustomProductPages_updateInstance"
        }
        let wire = CPPWire()
        if verb == "show" { await wire.set(visible: false) }
        if verb == "remove" { await wire.setCurrent(["keep", "fast"]) }
        let home = try productReviewTestRoot("page-routes-\(UUID())")
        defer { try? FileManager.default.removeItem(at: home) }
        let config = home.appendingPathComponent(".config/pellar/config.json")
        try FileManager.default.createDirectory(at: config.deletingLastPathComponent(), withIntermediateDirectories: true)
        let object: JSONValue = ["schemaVersion": "pellar/1.0.0", "defaultProfile": "main",
            "profiles": ["main": ["identity": ["kind": "individual", "keyID": "main-key"], "privateKeyPath": "/synthetic/main.p8"],
                         "other": ["identity": ["kind": "individual", "keyID": "other-key"], "privateKeyPath": "/synthetic/other.p8"]],
            "capabilityProfiles": .object([operation: "other"])]
        try SecureLocalFile.writePrivate(CanonicalJSON.data(for: object), to: config.path)
        func run(_ args: [String]) async throws -> Envelope {
            let out = OutputLines()
            await ASCOverrides.$environment.withValue(["HOME": home.path, "PELLAR_RECORDS_DIRECTORY": home.appendingPathComponent("records").path]) {
                await ASCOverrides.$transport.withValue(wire) {
                    _ = await CLIRunner.run(root: PellarCommand.self, toolName: "pellar", arguments: args + ["--json", "--non-interactive"],
                                            channels: .init(out: out.append, err: { _ in }))
                }
            }
            return try out.envelope()
        }
        func start(_ name: String) async throws -> (base: [String], grant: [String], run: (plan: ProductPagePlan, store: ProductPageJournalStore, grant: ProductPageAuthorization)) {
            let file = home.appendingPathComponent(name)
            let keyword = ["add", "remove"].contains(verb) ? ["--keyword", "fast"] : []
            let prepared = try await run(["custom-product-pages", "distribution", "--app", "88", "--page", "page", "--locale", "en-US",
                                          "--action", verb, "--output", file.path] + keyword)
            try #require(prepared.ok, "\(String(describing: prepared.error))")
            let sealed = try granted(file)
            let path = home.appendingPathComponent(name + "-grant.json")
            try SecureLocalFile.writePrivate(CanonicalJSON.data(for: sealed.grant), to: path.path)
            return (["--plan", file.path, "--journal", sealed.store.url.path], ["--authorization", path.path], sealed)
        }
        let first = try await start("first")
        let refused = try await run(["product-pages", "run", "resume"] + first.base + first.grant)
        #expect(!refused.ok)
        #expect(refused.error?.details?[ads: "operationID"] == .string(operation))
        #expect(await wire.writes.isEmpty)
        #expect(try first.run.store.load(plan: first.run.plan).events.count == 1)
        // Reads need no write route.
        #expect(try await run(["product-pages", "run", "reconcile"] + first.base).ok)
        #expect(try await run(["product-pages", "run", "cancel"] + first.base).ok)
        #expect(try first.run.store.load(plan: first.run.plan).cancelled)

        let second = try await start("second")
        _ = try await run(["product-pages", "run", "resume"] + second.base + second.grant)
        let resumed = try await run(["product-pages", "run", "resume", "--profile", "main"] + second.base + second.grant)
        #expect(resumed.ok, "\(String(describing: resumed.error))")
        #expect(try second.run.store.load(plan: second.run.plan).status(plan: second.run.plan) == "complete")
        #expect(await wire.writes.count == 1)
    }
}
