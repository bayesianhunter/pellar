import CryptoKit
import Foundation
import PellarASC
import PellarCore
import PellarExecution
import Testing
@testable import PellarCLI

func runStore(_ args: [String], http: StoreResearchHTTP = .init(fetch: { _ in
    Issue.record("Unexpected HTTP request")
    throw URLError(.badURL)
}), exit: Int32 = 0) async throws -> JSONValue {
    let out = OutputLines(), err = OutputLines()
    let transport = ScriptedTransport(bodies: [])
    let code = await ASCOverrides.$transport.withValue(transport) {
        await StoreResearchOverrides.$http.withValue(http) {
            await CLIRunner.run(root: PellarCommand.self, toolName: "pellar", arguments: ["aso"] + args + (args.contains("--json") ? [] : ["--json", "--non-interactive"]),
                channels: .init(out: { out.append($0) }, err: { err.append($0) }))
        }
    }
    let envelope = try out.envelope()
    #expect(envelope.command == "pellar aso " + args[0])
    #expect(transport.requests.isEmpty)
    #expect(!(out.text + err.text).contains("SyntheticBearer"))
    #expect(!(out.text + err.text).contains("REMOTE_SECRET"))
    #expect(!(out.text + err.text).contains("PRIVATE KEY"))
    #expect(!(out.text + err.text).contains("SEARCHADS.test-"))
    try #require(code == exit, "\(String(describing: envelope.error))")
    return envelope.data ?? .null
}

private extension JSONValue {
    subscript(_ field: String) -> JSONValue {
        guard case .object(let obj) = self, let value = obj[field] else { Issue.record("Missing \(field)"); return .null }
        return value
    }
    subscript(_ index: Int) -> JSONValue {
        guard case .array(let values) = self, values.indices.contains(index) else { Issue.record("Missing \(index)"); return .null }
        return values[index]
    }
}

private func response(_ text: String, status: Int = 200) -> ASCResponse {
    ASCResponse(statusCode: status, body: Data(text.utf8))
}

func publicStoreHTTP(time: Double, version: String = "1", results: [Int] = [456, 123]) -> StoreResearchHTTP {
    StoreResearchHTTP(fetch: { req in
        #expect(req.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(req.value(forHTTPHeaderField: "X-AP-Context") == nil)
        let url = try #require(req.url)
        #expect(url.host == "itunes.apple.com" && url.scheme == "https" && req.httpMethod == "GET")
        let query = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
        #expect(query.contains(URLQueryItem(name: "country", value: "AA")))
        if url.path == "/lookup" {
            return response(#"{"resultCount":2,"results":[{"trackId":123,"trackName":"One","version":"1"},{"trackId":456,"trackName":"Two","version":"\#(version)","description":"V\#(version)","screenshotUrls":["https://example.invalid/image/\#(version)"]}]}"#)
        }
        #expect(url.path == "/search")
        #expect(query.contains(URLQueryItem(name: "term", value: "a+b & 记录")))
        #expect(url.absoluteString.contains("%2B"))
        let rows = results.map { #"{"trackId":\#($0),"trackName":"App"}"# }.joined(separator: ",")
        return response(#"{"resultCount":\#(results.count),"results":[\#(rows)]}"#)
    }, now: { Date(timeIntervalSince1970: time) })
}

@Suite("Store research through the CLI")
struct StoreResearchTests {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    var market: [String] { ["--app", "123", "--country", "aa", "--history", root.path] }
    var observe: [String] { ["observe"] + market + ["--term", "a+b & 记录", "--competitor", "456"] }
    var ads: [String] { ["--ads-directory", root.path] }
    var query: [String] { ["popularity"] + market + ads + ["--genre", "SPORTS", "--month", "2024-02", "--ad-account", "22"] }

    @Test("position changes keep country and limit separate, listing changes use stable IDs, unknown is never a rank")
    func visibility() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try await runStore(observe, http: publicStoreHTTP(time: 100))
        #expect(first["observedPositions"]["a+b & 记录"] == 2)
        _ = try await runStore(observe, http: publicStoreHTTP(time: 200, version: "2", results: [123, 456]))
        _ = try await runStore(observe, http: publicStoreHTTP(time: 300, version: "2", results: [456]))
        _ = try await runStore(observe + ["--limit", "1"], http: publicStoreHTTP(time: 400, version: "2", results: []))
        let output = root.appendingPathComponent("review.json")
        let args = ["assess"] + market + ["--output", output.path]
        _ = try await runStore(["assess"] + market + ["--output", root.appendingPathComponent("123/AA/report.json").path], exit: 64)
        let review = try await runStore(args)
        #expect(try CanonicalJSON.string(for: review["nextChecks"]).contains("later date"))
        let series = review["visibility"]
        #expect(series[0]["status"] == "empty")
        #expect(series[1]["status"] == "not_observed")
        #expect(series[1]["samples"][1]["watched"][0]["positionDelta"] == -1)
        #expect(series[1]["samples"][2]["watched"][0]["positionDelta"] == .null)
        #expect(series[1]["latestPosition"] == .null)
        #expect(review["listings"][1]["latest"]["version"] == "2")
        let changes = try CanonicalJSON.string(for: review["listings"][1]["history"][1])
        #expect(changes.contains("orderedScreenshotURLsSHA256") && changes.contains("descriptionSHA256"))
        #expect(!changes.contains("example.invalid"))
        #expect(try CanonicalJSON.value(from: Data(contentsOf: output)) == review)
        _ = try await runStore(args, exit: 78)
        guard case .string(let file) = first["artifacts"]["observationPath"] else { Issue.record("missing path"); return }
        let permissions = try FileManager.default.attributesOfItem(atPath: file)[.posixPermissions] as? NSNumber
        #expect(permissions?.intValue == 0o600)
        try Data("{}".utf8).write(to: URL(fileURLWithPath: file))
        _ = try await runStore(["assess"] + market, exit: 81)
    }

    @Test("reject invalid scopes, duplicate apps, unauthenticated transport failures and malformed responses")
    func invalid() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try await runStore(observe + ["--competitor", "123"], exit: 64)
        _ = try await runStore(observe + ["--term", "a+b & 记录"], exit: 64)
        _ = try await runStore(query + ["--week-start", "2024-01-07"], exit: 64)
        _ = try await runStore(["accounts", "--ads-directory", ""], exit: 64)
        _ = try await runStore(query, exit: 78)
        _ = try await runStore(observe, http: publicStoreHTTP(time: 100, results: [123, 123]), exit: 80)
        for (status, code): (Int, Int32) in [(200, 80), (302, 80), (401, 76), (403, 77), (429, 79), (500, 75)] {
            _ = try await runStore(observe, http: .init(fetch: { _ in response("REMOTE_SECRET", status: status) }), exit: code)
        }
        #expect(!FileManager.default.fileExists(atPath: root.path))
    }

    @Test("weekly popularity requires one Sunday, a supported genre and an exact period")
    func weekly() throws {
        let query = try PopularityQuery(genre: "HEALTH_FITNESS", month: nil, weekStart: "2024-12-29", terms: ["run"], limit: 20)
        let body = query.body(country: "AA")
        #expect(body["timeRange"]["end"] == "2025-01-04")
        #expect(body["timeRange"]["granularity"] == "WEEKLY_SUN_SAT")
        #expect(body["filters"][2]["value"] == ["run"])
        for (genre, date) in [("SPORTS", "2024-12-30"), ("UNKNOWN", "2024-12-29")] {
            #expect(throws: OpsError.self) {
                try PopularityQuery(genre: genre, month: nil, weekStart: date, terms: [], limit: 20)
            }
        }
        let refused = try #require(throws: OpsError.self) {
            try PopularityQuery(genre: "UNKNOWN", month: "2024-12", weekStart: nil, terms: [], limit: 20)
        }
        #expect(refused.details?["genres"] == .array(PopularityQuery.genres.map(JSONValue.string)))
        #expect(StorePopularityCommand.helpMessage().contains("HEALTH_FITNESS"))
    }

    private func signIn(acl: Int = 22, country: String = "AA", requested: String = "AA", month: String = "2024-02", empty: Bool = false, term: String = "running",
                        name: String = "Test", pageSize: Int = 50, offset: Int = 0,
                        identifiers: String = "clientId SEARCHADS.test-client\nteamId SEARCHADS.test-team\nkeyId test-key\n") throws -> StoreResearchHTTP {
        let key = P256.Signing.PrivateKey()
        try SecureLocalFile.writePrivate(Data(identifiers.utf8), to: root.appendingPathComponent("identifiers.txt").path)
        // OpenSSL ecparam emits SEC1, whereas CryptoKit's default PEM contains PKCS#8.
        let sec1 = Data([0x30, 0x77, 0x02, 0x01, 0x01, 0x04, 0x20]) + key.rawRepresentation
            + Data([0xa0, 0x0a, 0x06, 0x08, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07, 0xa1, 0x44, 0x03, 0x42, 0])
            + key.publicKey.x963Representation
        let pem = "-----BEGIN EC PRIVATE KEY-----\n" + sec1.base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed]) + "\n-----END EC PRIVATE KEY-----\n"
        try SecureLocalFile.writePrivate(Data(pem.utf8), to: root.appendingPathComponent("private-key.pem").path)
        return adsHTTP(verification: key.publicKey, acl: acl, country: country, requested: requested, month: month,
            empty: empty, term: term, name: name, pageSize: pageSize, offset: offset)
    }

    private func adsHTTP(verification: P256.Signing.PublicKey, acl: Int = 22, country: String = "AA", requested: String = "AA",
                         month: String = "2024-02", empty: Bool = false, term: String = "running",
                         name: String = "Test", pageSize: Int = 50, offset: Int = 0) -> StoreResearchHTTP {
        return StoreResearchHTTP(fetch: { req in
            let url = try #require(req.url)
            if url.host == "appleid.apple.com" {
                #expect(url.path == "/auth/oauth2/token" && req.httpMethod == "POST")
                #expect(req.value(forHTTPHeaderField: "Authorization") == nil)
                let body = String(decoding: try #require(req.httpBody), as: UTF8.self)
                #expect(body.contains("scope=searchadsorg&client_id=SEARCHADS.test-client"))
                let jwt = try #require(body.components(separatedBy: "client_secret=").last).split(separator: ".").map(String.init)
                try #require(jwt.count == 3)
                let header = try CanonicalJSON.value(from: #require(Base64URL.decode(jwt[0])))
                #expect(header["kid"] == "test-key")
                let claims = try CanonicalJSON.value(from: #require(Base64URL.decode(jwt[1])))
                #expect(claims["iss"] == "SEARCHADS.test-team" && claims["sub"] == "SEARCHADS.test-client")
                #expect(claims["aud"] == "https://appleid.apple.com")
                let signature = try P256.Signing.ECDSASignature(rawRepresentation: #require(Base64URL.decode(jwt[2])))
                #expect(verification.isValidSignature(signature, for: Data((jwt[0] + "." + jwt[1]).utf8)))
                return response(#"{"token_type":"Bearer","access_token":"SyntheticBearer"}"#)
            }
            #expect(url.host == "api.ads.apple.com")
            #expect(req.value(forHTTPHeaderField: "Authorization") == "Bearer SyntheticBearer")
            if url.path == "/v1/acls" {
                #expect(req.httpMethod == "GET" && req.value(forHTTPHeaderField: "X-AP-Context") == nil)
                return response(#"{"result":{"acls":[{"adAccount":{"id":\#(acl),"name":"\#(name)"},"roles":["ReadOnly"]}]}}"#)
            }
            #expect(url.path == "/v1/insights/apps/search-term-popularity/query" && req.httpMethod == "POST")
            #expect(req.value(forHTTPHeaderField: "X-AP-Context") == "adAccountId=22")
            let body = try CanonicalJSON.value(from: #require(req.httpBody))
            #expect(body["timeRange"]["start"] == "2024-02-01" && body["timeRange"]["end"] == "2024-02-29")
            #expect(.string(requested) == body["filters"][0]["value"] && body["filters"][1]["value"] == "SPORTS")
            let row = empty ? "" : #"{"countryOrRegion":"\#(country)","genre":"SPORTS","month":"\#(month)","rankInGenre":7,"searchTerm":"\#(term)","searchPopularity1to100":66}"#
            return response(#"{"result":{"rows":[\#(row)]},"pagination":{"offset":\#(offset),"pageSize":\#(pageSize)}}"#)
        })
    }

    private var start: [String] { ["init", "--goal", "apple-ads", "--profile", "research"] }
    private var registration: String { "clientId\nSEARCHADS.test-client\nteamId：\r\nSEARCHADS.test-team\nkeyId = test-key" }
    private var config: URL { root.appendingPathComponent(".config/pellar/config.json") }

    private func machine(_ argv: [String], paste: String? = nil, http: StoreResearchHTTP? = nil,
                         exit: Int32 = 0, home: URL? = nil) async throws -> JSONValue {
        let out = OutputLines(), err = OutputLines()
        let wire = ScriptedTransport(bodies: [])
        let args = argv.filter { $0 != "--json" && $0 != "--non-interactive" } + ["--json", "--non-interactive"]
        let code = await ASCOverrides.$environment.withValue(["HOME": (home ?? root).path]) {
            await ASCOverrides.$transport.withValue(wire) {
                await UninstallStorage.$removeReviewLogins.withValue({ #expect(args.contains("--purge")) }) {
                    await AdsOnboarding.$clipboard.withValue({
                        if paste == nil { Issue.record("Unrequested pasteboard read") }
                        return paste
                    }) {
                        await StoreResearchOverrides.$http.withValue(http ?? .init(fetch: { _ in
                            Issue.record("Unexpected request"); throw URLError(.badURL)
                        })) {
                            await CLIRunner.run(root: PellarCommand.self, toolName: "pellar", arguments: args,
                                channels: .init(out: out.append, err: err.append))
                        }
                    }
                }
            }
        }
        let envelope = try out.envelope()
        #expect(wire.requests.isEmpty)
        for forbidden in ["REMOTE_SECRET", "SyntheticBearer", "PRIVATE KEY", "SEARCHADS.test-", "test-key"] {
            #expect(!(out.text + err.text).contains(forbidden))
        }
        try #require(code == exit, "\(argv.prefix(2)) \(String(describing: envelope.error))")
        return envelope.data ?? envelope.error?.details ?? .null
    }

    private func next(_ result: JSONValue) throws -> [String] {
        let argv = try JSONDecoder().decode([String].self, from: JSONEncoder().encode(result["setup"]["nextAction"]["command"]))
        try #require(argv.first == "pellar")
        return Array(argv.dropFirst())
    }

    @Test("a fresh Ads-only machine follows init through doctor, account selection, query and offline assessment")
    func setupJourney() async throws {
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        let first = try await machine(["init", "--goal", "apple-ads"])
        #expect(first["setup"]["nextAction"]["kind"] == "answer")
        #expect(first["setup"]["nextAction"]["questions"][0]["options"] == ["generate"])
        #expect(!fm.fileExists(atPath: root.path))
        let approve = try next(first) + ["--answer", "ads_key=generate"]
        let prepared = try await machine(approve)
        #expect(prepared["setup"]["nextAction"]["kind"] == "act")
        #expect(prepared["configurationWritten"] == true && prepared["secretsWritten"] == true)
        let action = prepared["setup"]["nextAction"]["actions"][0]
        guard case .string(let pem) = action["publicKeyPEM"] else { Issue.record("Missing public key"); return }
        let http = adsHTTP(verification: try P256.Signing.PublicKey(pemRepresentation: pem))
        let pending = try LocalConfiguration.decode(Data(contentsOf: config))
        #expect(pending.defaultProfile == nil && pending.profiles.isEmpty && pending.projects.isEmpty)
        let key = try #require(pending.adsProfiles["apple-ads"])
        let privateFile = URL(fileURLWithPath: key.privateKeyPath)
        #expect(key.identifiers == nil && key.privateKeyPath.hasSuffix("/.appstoreconnect/private_keys/AppleAds_apple-ads.pem"))
        for file in [privateFile, config] {
            let attributes = try fm.attributesOfItem(atPath: file.path)
            #expect(attributes[.posixPermissions] as? Int == 0o600)
        }
        #expect(!fm.fileExists(atPath: root.appendingPathComponent(".config/pellar/apple-ads").path))
        let again = try await machine(["aso", "setup"])
        #expect(again["setup"] == prepared["setup"] && again["configurationWritten"] == false)
        let paste = try next(prepared)
        #expect(paste.contains("--import-ads-clipboard"))
        let bad = try await machine(paste, paste: "clientId REMOTE_SECRET", exit: 78)
        #expect(bad["setup"]["status"] == "blocked")
        #expect(try !next(bad).contains("--import-ads-clipboard"))
        #expect(try LocalConfiguration.decode(Data(contentsOf: config)) == pending)
        let ready = try await machine(paste, paste: registration)
        #expect(ready["setup"]["status"] == "ready" && ready["setup"]["nextAction"]["kind"] == "run")
        _ = try await machine(paste, exit: 64)
        let verify = try next(ready)
        let offline = try await machine(verify + ["--no-probe"])
        #expect(offline["setup"]["status"] == "unknown")
        let verified = try await machine(verify, http: http)
        #expect(verified["setup"]["status"] == "complete")
        let accounts = try await machine(["aso", "accounts"], http: http)
        #expect(accounts["accounts"][0]["adAccount"]["id"] == 22)
        let sample = try await machine(["aso", "popularity"] + market +
            ["--genre", "SPORTS", "--month", "2024-02", "--ad-account", "22"], http: http)
        #expect(sample["status"] == "observed")
        let review = try await machine(["aso", "assess"] + market)
        #expect(review["popularity"][0]["rows"][0]["searchPopularity1to100"] == 66)
        let noAccess = StoreResearchHTTP(fetch: { _ in response("REMOTE_SECRET", status: 403) })
        let blocked = try await machine(verify, http: noAccess, exit: 77)
        #expect(blocked["setup"]["status"] == "blocked")
        let retained = try Data(contentsOf: privateFile)
        let inventory = try await machine(["uninstall"])
        #expect(inventory["unrecognized"] == [])
        _ = try await machine(["uninstall", "--purge"])
        #expect(!fm.fileExists(atPath: config.path))
        #expect(try Data(contentsOf: privateFile) == retained)
        let reuse = try await machine(["init", "--goal", "apple-ads"])
        #expect(reuse["setup"]["nextAction"]["questions"][0]["options"] == ["reuse"])
        let restored = try await machine(next(reuse) + ["--answer", "ads_key=reuse"])
        #expect(restored["setup"]["nextAction"]["actions"][0]["publicKeyPEM"] == .string(pem))
        #expect(restored["secretsWritten"] == false)
    }

    @Test("adding Ads later preserves ASC identities, routes, bindings and registration when renaming or deleting")
    func addAdsLater() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        var asc = LocalConfiguration.empty
        asc.profiles["release"] = .inline(identity: .team(issuerID: "11111111-2222-4333-8444-555555555555", keyID: "RELEASEKEY"),
            privateKeyPath: root.appendingPathComponent("AuthKey_RELEASEKEY.p8").path)
        asc.defaultProfile = "release"
        asc.capabilityProfiles[.analyticsReports] = "release"
        asc.projects["demo"] = .init(checkout: nil, profile: "release", keychainLocators: [])
        asc.registryDirectories = [root.path]
        _ = try asc.commit(replacing: nil, at: config.path)
        _ = try await machine(["init", "--goal", "apple-ads", "--profile", "release"], exit: 78)
        _ = try await machine(["init", "--goal", "reports", "--import-ads-clipboard"], exit: 64)
        _ = try await machine(start + ["--app", "123"], exit: 64)
        let prepared = try await machine(start + ["--answer", "ads_key=generate", "--no-probe"])
        let ready = try await machine(next(prepared), paste: registration)
        #expect(try next(ready).contains("--no-probe"))
        let update = ["profiles", "update", "research", "--import-ads-clipboard"]
        _ = try await machine(update + ["--issuer-id", "11111111-2222-4333-8444-555555555555"], exit: 64)
        _ = try await machine(["profiles", "update", "release", "--import-ads-clipboard"], exit: 78)
        let before = try Data(contentsOf: config)
        _ = try await machine(update, paste: "REMOTE_SECRET", exit: 78)
        #expect(try Data(contentsOf: config) == before)
        let corrected = try await machine(update, paste: registration.replacingOccurrences(of: "test-key", with: "another-key"))
        #expect(corrected["configurationWritten"] == true)
        let mixed = try LocalConfiguration.decode(Data(contentsOf: config))
        #expect(mixed.adsProfiles["research"]?.identifiers?.key == "another-key")
        var projected = mixed
        projected.adsProfiles = [:]
        #expect(projected == asc)
        let file = try #require(mixed.adsProfiles["research"]).privateKeyPath
        #expect(throws: OpsError.self) { try mixed.credentialProfile(explicit: "research", project: nil) }
        let listing = try await machine(["profiles", "list"])
        #expect(listing["profiles"][0]["provider"] == "app-store-connect")
        #expect(listing["profiles"][1]["provider"] == "apple-ads")
        _ = try await machine(["profiles", "rename", "research", "--new-name", "release"], exit: 78)
        _ = try await machine(["profiles", "rename", "release", "--new-name", "research"], exit: 78)
        _ = try await machine(["profiles", "rename", "research", "--new-name", "keywords"])
        _ = try await machine(["aso", "accounts", "--profile", "release"], exit: 78)
        _ = try await machine(["aso", "accounts", "--profile", "keywords"] + ads, exit: 64)
        let renamed = try LocalConfiguration.decode(Data(contentsOf: config))
        #expect(renamed.adsProfiles["keywords"] == mixed.adsProfiles["research"])
        _ = try await machine(["profiles", "delete", "keywords"])
        #expect(try LocalConfiguration.decode(Data(contentsOf: config)) == asc)
        #expect(FileManager.default.fileExists(atPath: file))
    }

    @Test("Ads directory permission checks precede generate and reuse questions and repeat at confirmation", arguments: [false, true])
    func privateKeyDirectory(reuse: Bool) async throws {
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        let directory = root.appendingPathComponent(".appstoreconnect/private_keys")
        let key = directory.appendingPathComponent("AppleAds_research.pem")
        let original = Data(P256.Signing.PrivateKey().pemRepresentation.utf8)
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        if reuse { try SecureLocalFile.writePrivate(original, to: key.path) }
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
        let blocked = try await machine(start + ["--no-probe"], exit: 78)
        #expect(blocked["setup"]["status"] == "blocked")
        guard case .string(let reason) = blocked["setup"]["nextAction"]["reason"] else {
            Issue.record("Missing directory repair"); return
        }
        #expect(reason.contains(directory.path) && reason.contains("chmod 700"))
        #expect(try next(blocked).contains("--no-probe"))
        #expect(try fm.attributesOfItem(atPath: directory.path)[.posixPermissions] as? Int == 0o755)
        #expect(!fm.fileExists(atPath: config.path))
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        let question = try await machine(next(blocked))
        let answer = reuse ? "reuse" : "generate"
        #expect(question["setup"]["nextAction"]["questions"][0]["options"] == .array([.string(answer)]))
        let approve = try next(question) + ["--answer", "ads_key=" + answer]
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
        _ = try await machine(approve, exit: 78)
        #expect(!fm.fileExists(atPath: config.path))
        #expect(fm.fileExists(atPath: key.path) == reuse)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        let prepared = try await machine(approve)
        #expect(prepared["secretsWritten"] == .bool(!reuse))
        if reuse { #expect(try Data(contentsOf: key) == original) }
    }

    @Test("an empty or partial default Ads directory never forces import or loses files", arguments: [false, true])
    func incompleteLegacyDirectory(partial: Bool) async throws {
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        let directory = root.appendingPathComponent(".config/pellar/apple-ads")
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let text = directory.appendingPathComponent("identifiers.txt")
        if partial { try Data("REMOTE_SECRET".utf8).write(to: text) }
        let explicit = try await machine(start + ["--ads-directory", directory.path], exit: 78)
        #expect(try next(explicit).contains(directory.path))
        guard case .string(let reason) = explicit["setup"]["nextAction"]["reason"] else {
            Issue.record("Missing legacy key path"); return
        }
        #expect(reason.contains(directory.appendingPathComponent("private-key.pem").path))
        for name in ["research", "another"] {
            let offer = try await machine(["init", "--goal", "apple-ads", "--profile", name])
            #expect(offer["setup"]["nextAction"]["questions"][0]["options"] == ["generate"])
        }
        _ = try await machine(start + ["--answer", "ads_key=import"], exit: 64)
        #expect(!fm.fileExists(atPath: config.path))
        let result = try await machine(["aso", "setup", "--profile", "research", "--prepare"])
        #expect(result["secretsWritten"] == true)
        #expect(try fm.contentsOfDirectory(atPath: directory.path) == (partial ? ["identifiers.txt"] : []))
        if partial { #expect(try Data(contentsOf: text) == Data("REMOTE_SECRET".utf8)) }
    }

    @Test("a symlinked config parent supports Ads generation and reuse but never legacy key import")
    func linkedConfigParent() async throws {
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        let physical = root.appendingPathComponent("dotfiles")
        try fm.createDirectory(at: physical, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: root.appendingPathComponent(".config"), withDestinationURL: physical)
        let initial = try await machine(start)
        #expect(initial["setup"]["nextAction"]["questions"][0]["options"] == ["generate"])
        let generated = try await machine(next(initial) + ["--answer", "ads_key=generate"])
        #expect(generated["setup"]["status"] == "needs_action")
        let runtime = root.appendingPathComponent(".appstoreconnect/private_keys/AppleAds_research.pem")
        let original = try Data(contentsOf: runtime)
        _ = try await machine(["profiles", "delete", "research"])
        let offer = try await machine(start)
        #expect(offer["setup"]["nextAction"]["questions"][0]["options"] == ["reuse"])
        _ = try await machine(next(offer) + ["--answer", "ads_key=reuse"])
        #expect(try Data(contentsOf: runtime) == original)
        let legacy = physical.appendingPathComponent("pellar/apple-ads/private-key.pem")
        try SecureLocalFile.writePrivate(original, to: legacy.path)
        let blocked = try await machine(["init", "--goal", "apple-ads", "--profile", "other"], exit: 78)
        #expect(try CanonicalJSON.string(for: blocked["setup"]["nextAction"]["reason"]).contains("physical directory"))
        #expect(try Data(contentsOf: legacy) == original)
    }

    @Test("legacy imports check only their own key directory and never follow a substituted key")
    func legacyKeyDiscovery() async throws {
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        let directory = root.appendingPathComponent(".config/pellar/apple-ads")
        let key = directory.appendingPathComponent("private-key.pem")
        let other = root.appendingPathComponent(".appstoreconnect/private_keys")
        try fm.createDirectory(at: other, withIntermediateDirectories: true)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: other.path)
        try SecureLocalFile.writePrivate(Data(P256.Signing.PrivateKey().pemRepresentation.utf8), to: key.path)
        let offer = try await machine(start)
        #expect(offer["setup"]["nextAction"]["questions"][0]["options"] == ["import"])
        let moved = directory.appendingPathComponent("saved.pem")
        try fm.moveItem(at: key, to: moved)
        try fm.createSymbolicLink(at: key, withDestinationURL: moved)
        _ = try await machine(next(offer) + ["--answer", "ads_key=import"], exit: 78)
        #expect(!fm.fileExists(atPath: config.path))
        try fm.removeItem(at: key)
        try fm.moveItem(at: moved, to: key)
        let imported = try await machine(next(offer) + ["--answer", "ads_key=import"])
        #expect(imported["secretsWritten"] == false && imported["setup"]["status"] == "needs_action")
    }

    @Test("legacy Ads import keeps the original files through purge and blocks unrelated files")
    func legacyAdsImport() async throws {
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        let http = try signIn()
        let home = root.appendingPathComponent("machine")
        let legacy = home.appendingPathComponent(".config/pellar/apple-ads")
        for name in ["identifiers.txt", "private-key.pem"] {
            try SecureLocalFile.writePrivate(Data(contentsOf: root.appendingPathComponent(name)), to: legacy.appendingPathComponent(name).path)
        }
        let original = try Data(contentsOf: legacy.appendingPathComponent("identifiers.txt"))
        let first = try await machine(start, home: home)
        #expect(first["setup"]["nextAction"]["questions"][0]["options"] == ["import"])
        let imported = try await machine(next(first) + ["--answer", "ads_key=import"], home: home)
        #expect(imported["configurationWritten"] == true && imported["secretsWritten"] == false)
        _ = try await machine(["aso", "accounts", "--profile", "research"], http: http, home: home)
        let extra = legacy.appendingPathComponent("unrelated.txt")
        try Data().write(to: extra)
        _ = try await machine(["uninstall", "--purge"], exit: 78, home: home)
        try fm.removeItem(at: extra)
        let inventory = try await machine(["uninstall"], home: home)
        #expect(inventory["unrecognized"] == [])
        _ = try await machine(["uninstall", "--purge"], home: home)
        #expect(try Data(contentsOf: legacy.appendingPathComponent("identifiers.txt")) == original)
        #expect(fm.fileExists(atPath: legacy.appendingPathComponent("private-key.pem").path))
    }

    @Test("multiple profiles, unsafe input, substituted keys and mismatched legacy pairs fail closed")
    func setupGuards() async throws {
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        let generated = try await machine(start + ["--answer", "ads_key=generate"])
        _ = try await machine(next(generated), paste: registration)
        _ = try await machine(["init", "--goal", "apple-ads", "--profile", "second", "--answer", "ads_key=generate"])
        _ = try await machine(["aso", "accounts"], exit: 78)
        let local = try LocalConfiguration.decode(Data(contentsOf: config))
        let current = try #require(local.adsProfiles["research"])
        let other = Data(P256.Signing.PrivateKey().pemRepresentation.utf8)
        try SecureLocalFile.writePrivate(other, to: current.privateKeyPath)
        _ = try await machine(["aso", "accounts", "--profile", "research"], exit: 78)
        _ = try await machine(start, exit: 78)
        let preview = try await machine(["doctor", "--goal", "apple-ads", "--profile", "research", "--no-probe"])
        #expect(preview["setup"]["status"] == "unknown")
        #expect(try Data(contentsOf: URL(fileURLWithPath: current.privateKeyPath)) == other)
        let legacy = root.appendingPathComponent("legacy")
        let partial = legacy.appendingPathComponent("identifiers.txt")
        try SecureLocalFile.writePrivate(Data("REMOTE_SECRET".utf8), to: partial.path)
        let attempt = ["init", "--goal", "apple-ads", "--profile", "other", "--answer", "ads_key=import", "--ads-directory"]
        _ = try await machine(attempt + [legacy.path], exit: 78)
        #expect(!fm.fileExists(atPath: legacy.appendingPathComponent("private-key.pem").path))
        for path in ["relative", "/", root.path + "/../other", root.path + "/."] {
            _ = try await machine(attempt + [path], exit: 64)
        }
        let link = root.appendingPathComponent("alias")
        try fm.createSymbolicLink(at: link, withDestinationURL: legacy)
        _ = try await machine(attempt + [link.path], exit: 78)
        try SecureLocalFile.writePrivate(other, to: legacy.appendingPathComponent("private-key.pem").path)
        let pub = legacy.appendingPathComponent("public-key.pem")
        try fm.createSymbolicLink(at: pub, withDestinationURL: partial)
        _ = try await machine(attempt + [legacy.path], exit: 78)
        try fm.removeItem(at: pub)
        try SecureLocalFile.writePrivate(Data(P256.Signing.PrivateKey().publicKey.pemRepresentation.utf8), to: pub.path)
        _ = try await machine(attempt + [legacy.path], exit: 78)
    }

    @Test("successful authentication still distinguishes absent and ambiguous account access")
    func accountSelection() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try signIn()
        let two = #"{"adAccount":{"id":1},"roles":[]},{"adAccount":{"id":2},"roles":["ReadOnly"]}"#
        for (rows, status) in [("", "no_accounts"), (two, "multiple_accounts")] {
            let http = StoreResearchHTTP(fetch: { request in
                if request.url?.host == "appleid.apple.com" {
                    return response(#"{"token_type":"Bearer","access_token":"SyntheticBearer"}"#)
                }
                #expect(request.url?.path == "/v1/acls")
                return response(#"{"result":{"acls":[\#(rows)]}}"#)
            })
            let result = try await runStore(["accounts"] + ads, http: http)
            #expect(result["status"] == .string(status))
        }
    }

    @Test("Apple Ads accepts pasted labels and values without rewriting the identifiers file")
    func pastedIdentifiers() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        for text in [
            "clientId\nSEARCHADS.test-client\nteamId\nSEARCHADS.test-team\nkeyId\ntest-key",
            "\u{feff}teamId：\r\nSEARCHADS.test-team\r\n\r\nclientId:\tSEARCHADS.test-client\nkeyId = test-key",
            "keyId test-key clientId SEARCHADS.test-client teamId SEARCHADS.test-team"
        ] {
            let http = try signIn(identifiers: text)
            _ = try await runStore(["accounts"] + ads, http: http)
            let original = try Data(contentsOf: root.appendingPathComponent("identifiers.txt"))
            #expect(original == Data(text.utf8))
        }
        for text in [
            "clientId SEARCHADS.a teamId SEARCHADS.b keyId",
            "clientId SEARCHADS.a clientId SEARCHADS.b keyId test-key",
            "clientId SEARCHADS.a teamId SEARCHADS.b keyId test-key REMOTE_SECRET",
            "clientId SEARCHADS.a teamId SEARCHADS.b keyId test&key",
            "clientId SEARCHADS. teamId SEARCHADS.b keyId test-key"
        ] {
            _ = try signIn(identifiers: text)
            _ = try await runStore(["accounts"] + ads, exit: 78)
        }
    }

    @Test("short pages may report their actual size, but a shifted or inconsistent page fails")
    func shortPages() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let args = query + ["--term", "running", "--term", "yoga"]
        let short = try await runStore(args, http: signIn(pageSize: 1))
        #expect(short["sample"]["unreturnedTerms"] == ["yoga"])
        #expect(short["sample"]["atLimit"] == false)
        let none = try await runStore(args, http: signIn(empty: true, pageSize: 0))
        #expect(none["status"] == "empty")
        _ = try await runStore(args, http: signIn(pageSize: 2), exit: 80)
        _ = try await runStore(args, http: signIn(pageSize: 1, offset: 1), exit: 80)
    }

    @Test("dedicated OAuth and ACL bind a query to one account, never to an ASC key or campaign")
    func insights() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let http = try signIn()
        let accounts = try await runStore(["accounts"] + ads, http: http)
        #expect(accounts["accounts"][0]["adAccount"]["id"] == 22)
        let report = try await runStore(query + ["--term", "running", "--term", "yoga"], http: http)
        #expect(report["sample"]["unreturnedTerms"] == ["yoga"])
        #expect(report["sample"]["rows"][0]["searchPopularity1to100"] == 66)
        let review = try await runStore(["assess"] + market)
        #expect(review["popularity"][0]["rows"][0]["rankInGenre"] == 7)
        #expect(review["visibility"] == .array([]))
        _ = try await runStore(["accounts"] + ads, http: signIn(name: "SyntheticBearer"), exit: 80)
        _ = try await runStore(["accounts"] + ads, http: signIn(name: #"Unexpected\nline"#), exit: 80)
        _ = try await runStore(query, http: signIn(acl: 99), exit: 77)
        _ = try await runStore(query, http: signIn(country: "BB"), exit: 80)
        _ = try await runStore(query, http: signIn(month: "2024-03"), exit: 80)
        _ = try await runStore(query, http: signIn(term: "SyntheticBearer"), exit: 80)
        _ = try await runStore(observe, http: publicStoreHTTP(time: 550))
        let combined = try await runStore(["assess"] + market)
        #expect(combined["visibility"][0]["latestPosition"] == 2)
        #expect(combined["popularity"] == review["popularity"])
        let noRows = try await runStore(query, http: signIn(empty: true))
        #expect(noRows["status"] == "empty")
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: root.appendingPathComponent("private-key.pem").path)
        _ = try await runStore(query, exit: 78)
    }
}

extension StoreResearchTests {
    @Test("market demand without an app uses only the selected Ads identity and scoped period")
    func marketPopularity() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("market.json").path
        let args = ["market", "scan", "--country", "nz", "--genre", "SPORTS", "--period", "2024-02",
                    "--ad-account", "22", "--skip-charts", "--depth", "0", "--output", path] + ads
        let result = try await machine(args, http: signIn(country: "NZ", requested: "NZ", pageSize: 100))
        #expect(result["status"] == "captured")
        let report = try await machine(["market", "report", "--snapshot", path, "--all-terms"])
        let term = report["markets"][0]["terms"][0]
        #expect(term["trend"]["popularity"] == 66 && term["screen"] == "not_sampled")
        #expect(term["demandSource"] == "ads" && term["trend"]["rankInGenre"] == 7)
        let second = args.map { $0 == path ? path + ".second" : $0 }
        let wrong = try await machine(second, http: signIn(country: "IE", requested: "NZ", pageSize: 100))
        #expect(wrong["status"] == "empty" && wrong["failures"][0]["reason"] == "remote_state_error")
    }
}

extension StoreResearchTests {
    @Test("market pagination validates offsets and never treats a repeated page as fresh demand")
    func marketPages() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("paged.json").path
        let auth = try signIn()
        let http = StoreResearchHTTP(fetch: { request in
            guard request.url?.path.hasSuffix("/search-term-popularity/query") == true else {
                return try await auth.fetch(request)
            }
            let body = try CanonicalJSON.value(from: #require(request.httpBody))
            let offset = try #require(body["pagination"]["offset"].adsInt)
            #expect(offset == 0 || offset == 100)
            let rows = (1...100).map { i in
                #"{"countryOrRegion":"NZ","genre":"SPORTS","month":"2024-02","rankInGenre":\#(i),"searchTerm":"sample \#(i)","searchPopularity1to100":64}"#
            }.joined(separator: ",")
            return response(#"{"result":{"rows":[\#(rows)]},"pagination":{"offset":\#(offset),"pageSize":100}}"#)
        })
        let result = try await machine(["market", "scan", "--country", "NZ", "--genre", "SPORTS", "--period", "2024-02",
                                        "--pages", "3", "--ad-account", "22", "--skip-charts", "--depth", "0",
                                        "--output", path] + ads, http: http)
        #expect(result["status"] == "partial" && result["records"] == 1)
        #expect(result["failures"][0]["page"] == 2)
    }

    @Test("an Apple Ads rate limit is not waited out and defers public reads too")
    func marketAdsRateLimit() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("limited.json").path
        let auth = try signIn(), calls = OutputLines()
        let http = StoreResearchHTTP(fetch: { request in
            if request.url?.path == "/search" { calls.append("search") }
            guard request.url?.path.hasSuffix("/search-term-popularity/query") == true else { return try await auth.fetch(request) }
            calls.append("ads")
            return .init(statusCode: 429, headers: ["Retry-After": "5"])
        }, wait: { _ in calls.append("wait") })
        let result = try await machine(["market", "scan", "--country", "NZ", "--genre", "SPORTS", "--period", "2024-01", "--period", "2024-02",
                                        "--term", "trail", "--ad-account", "22", "--skip-charts", "--depth", "0", "--output", path] + ads, http: http)
        #expect(calls.lines == ["ads"] && result["records"] == 0)
        #expect(result["failures"][0]["retryAfterSeconds"] == 5)
        #expect(result["failures"].adsArray?.map { $0["reason"] } == ["rate_limited", "rate_limited", "rate_limited"])
    }

    @Test("market pages continue at the next offset, stop at a short page and read the account list once")
    func marketPagesContinue() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("continued.json").path
        let auth = try signIn(), calls = OutputLines()
        let http = StoreResearchHTTP(fetch: { request in
            guard request.url?.path.hasSuffix("/search-term-popularity/query") == true else {
                if request.url?.path.hasSuffix("/acls") == true { calls.append("acls") }
                return try await auth.fetch(request)
            }
            let body = try CanonicalJSON.value(from: #require(request.httpBody))
            let offset = try #require(body["pagination"]["offset"].adsInt)
            calls.append("\(offset)")
            let count = offset == 0 ? 100 : 30
            let rows = (1...count).map { i in
                #"{"countryOrRegion":"NZ","genre":"SPORTS","month":"2024-02","rankInGenre":\#(offset + i),"searchTerm":"sample \#(offset + i)","searchPopularity1to100":64}"#
            }.joined(separator: ",")
            return response(#"{"result":{"rows":[\#(rows)]},"pagination":{"offset":\#(offset),"pageSize":\#(count)}}"#)
        })
        let result = try await machine(["market", "scan", "--country", "NZ", "--genre", "SPORTS", "--period", "2024-02",
                                        "--pages", "5", "--ad-account", "22", "--skip-charts", "--depth", "0",
                                        "--output", path] + ads, http: http)
        #expect(result["status"] == "captured" && result["records"] == 2 && calls.lines == ["acls", "0", "100"])
        let report = try await machine(["market", "report", "--snapshot", path, "--all-terms"])
        #expect(report["markets"][0]["terms"].adsArray?.count == 130)
    }
}
