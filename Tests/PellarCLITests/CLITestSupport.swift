import PellarASC
import PellarCore
import Foundation

/// Thread-safe collector for one CLI output channel.
final class OutputLines: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []

    func append(_ line: String) { lock.withLock { storage.append(line) } }
    var lines: [String] { lock.withLock { storage } }
    var text: String { lines.joined(separator: "\n") }
    func envelope() throws -> Envelope { try JSONDecoder().decode(Envelope.self, from: Data(text.utf8)) }
}

/// Transport double that replays scripted responses in order and records every request.
final class ScriptedTransport: ASCTransporting, @unchecked Sendable {
    private let lock = NSLock()
    private var responses: [ASCResponse]
    private var storage: [ASCRequest] = []

    init(_ responses: [ASCResponse]) {
        self.responses = responses
    }

    /// Each body is answered with HTTP 200.
    convenience init(bodies: [String]) {
        self.init(bodies.map { ASCResponse(statusCode: 200, body: Data($0.utf8)) })
    }

    func send(_ request: ASCRequest) async throws -> ASCResponse {
        try lock.withLock {
            storage.append(request)
            guard !responses.isEmpty else {
                throw OpsError(code: .internalError, message: "ScriptedTransport ran out of responses")
            }
            return responses.removeFirst()
        }
    }

    var requests: [ASCRequest] { lock.withLock { storage } }
    var recordedRequests: [ASCRequest] { requests }
}
