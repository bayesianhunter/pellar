import CryptoKit
import Foundation
import PellarCore
import Testing
@testable import PellarExecution

@Suite("The last observed state of an ads object")
struct AdsObservedStateTests {
    struct Answer {
        let source: AdsObservedState.Source
        let status: JSONValue
        var readable: Bool { ["ENABLED", "PAUSED"].contains(status) }
    }
    static let answers = AdsObservedState.Source.allCases.flatMap { source in
        (["ENABLED", "PAUSED", .null] as [JSONValue]).map { Answer(source: source, status: $0) }
    }

    /// Every order of the six possible answers. A command always begins with a read by ID.
    static func sequences(_ length: Int) -> [[Answer]] {
        (1..<length).reduce(answers.filter { $0.source == .byID }.map { [$0] }) { found, _ in
            found.flatMap { head in answers.map { head + [$0] } }
        }
    }

    static func read(_ status: JSONValue, _ second: Int, _ resource: AdsResource = .adgroups) throws -> AdsFields {
        try AdsObservedState.read(["id": 22, "status": status, "systemStatus": .string("at \(second)")], resource,
                                  at: Date(timeIntervalSince1970: TimeInterval(second)))
    }

    /// What one command saves after these answers.
    static func evidence(_ answers: ArraySlice<Answer>) throws -> AdsFields {
        let first = try read(answers.first!.status, answers.startIndex)
        return try answers.indices.dropFirst().reduce(first) { state, index in
            AdsObservedState.next(try read(answers[index].status, index), answers[index].source, after: state)
        }
    }

    @Test("Only a read by ID that says PAUSED ends the delivery warning, in every order of answers", arguments: 1...4)
    func everyOrder(length: Int) throws {
        for answers in Self.sequences(length) {
            let settled = answers.lastIndex { $0.source == .byID && $0.readable }
            let known = answers.lastIndex { $0.status == "ENABLED" || ($0.source == .byID && $0.readable) }
            let incomplete = answers.lastIndex { !$0.readable }.map { $0 > settled ?? -1 } ?? false
            // One command, or two commands with a journal between them, must know the same.
            let splits = [0] + answers.indices.dropFirst().filter { answers[$0].source == .byID }
            for split in splits {
                var state: AdsFields = [:]
                if split > 0 { state = AdsObservedState.adding(try Self.evidence(answers[..<split]), to: state) }
                state = AdsObservedState.adding(try Self.evidence(answers[split...]), to: state)
                let name = Comment(rawValue: answers.map { "\($0.source) \($0.status)" }.joined(separator: ", ") + " split at \(split)")
                #expect((state["latestReadIncomplete"] == true) == incomplete, name)
                if let known {
                    // Status, time and the other fields come from the same answer.
                    let expected = try Self.read(answers[known].status, known)
                    for key in ["observedStatus", "observedAt", "systemStatus"] { #expect(state[key] == expected[key], name) }
                } else {
                    #expect(state["observedStatus"] == nil && state["observedAt"] == nil, name)
                }
            }
        }
    }

    @Test("Only a complete answer to a request for the object itself can say PAUSED")
    func attribution() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try SecureLocalFile.writePrivate(Data(P256.Signing.PrivateKey().pemRepresentation.utf8), to: root.appendingPathComponent("private-key.pem").path)
        try SecureLocalFile.writePrivate(Data("clientId SEARCHADS.test-client teamId SEARCHADS.test-team keyId fixture".utf8),
                                         to: root.appendingPathComponent("identifiers.txt").path)
        let api = try await AdsInsights.connect(directory: root.path, http: StoreResearchHTTP(fetch: { _ in
            try .init(statusCode: 200, body: CanonicalJSON.data(for: ["access_token": "SyntheticBearer", "token_type": "Bearer"] as JSONValue))
        }, now: { Date(timeIntervalSince1970: 0) }))
        let account = AdsAccount(api: api, scope: try AdsScope(account: 77, market: StoreMarket(appID: "88", country: "us")),
                                 account: [:], currency: "USD", canManage: true)
        // The run changed 22. Nil is a listing or a missing field.
        for requested in [22, 23, nil] as [Int?] {
            for returned in [22, 23, 24, nil] as [Int?] {
                for status in ["ENABLED", "PAUSED", "UNKNOWN", .null] as [JSONValue] {
                    for (owner, deleted) in [(77, false), (.null, false), (77, .null), (78, false), (77, true)] as [(JSONValue, JSONValue)] {
                        let row: JSONValue = ["id": returned.map { .int($0) } ?? .null, "status": status, "adAccountId": owner, "deleted": deleted]
                        let name = Comment(rawValue: "requested \(String(describing: requested)), \(row)")
                        let found = account.answer(row, .adgroups, id: 22, requested: requested, at: Date(timeIntervalSince1970: 1))
                        let complete = returned == 22 && owner == 77 && deleted == false
                        let denied = owner == 78 || deleted == true
                        let named = returned == 22 || (returned == nil && requested == 22)
                        #expect((found != nil) == (complete || (named && !denied && status == "ENABLED")), name)
                        #expect((found?.1 == .byID) == (complete && requested == 22), name)
                        #expect((found?.0["latestReadIncomplete"] == true) == (found != nil && !(complete && ["ENABLED", "PAUSED"].contains(status))), name)
                        // After ENABLED, the warning ends in exactly one case.
                        let state = try found.map { AdsObservedState.next($0.0, $0.1, after: try Self.read("ENABLED", 0)) }
                        #expect((state?["observedStatus"] == "PAUSED") == (complete && requested == 22 && status == "PAUSED"), name)
                    }
                }
            }
        }
    }

    @Test("Only the two documented statuses are usable", arguments: [.null, "", "UNKNOWN", "enabled", "ACTIVE", 1, true] as [JSONValue])
    func unusable(status: JSONValue) throws {
        let enabled = try Self.read("ENABLED", 0)
        for source in AdsObservedState.Source.allCases {
            let state = AdsObservedState.next(try Self.read(status, 1), source, after: enabled)
            #expect(state == enabled.merging(["latestReadIncomplete": true]) { _, new in new })
        }
        // Creatives have no switch, so nothing is missing.
        #expect(try Self.read(status, 1, .creatives)["latestReadIncomplete"] == nil)
    }
}
