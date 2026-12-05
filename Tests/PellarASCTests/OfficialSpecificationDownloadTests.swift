import Foundation
import Testing
@testable import PellarASC
@testable import PellarCore

@Suite("The Apple OpenAPI download is bounded and accepted only from its official URL")
struct OfficialSpecificationDownloadTests {
    private let url = URL(string: "https://developer.apple.com/sample-code/app-store-connect/app-store-connect-openapi-specification.zip")!

    private func response(_ status: Int, url: URL? = nil, length: Int? = nil) -> HTTPURLResponse {
        HTTPURLResponse(url: url ?? self.url, statusCode: status, httpVersion: "HTTP/1.1",
                        headerFields: length.map { ["Content-Length": String($0)] })!
    }

    private func run(limit: Int, _ body: (OfficialSpecificationDownload.Receiver) -> Void) async -> Result<Data, any Error> {
        let receiver = OfficialSpecificationDownload.Receiver(url: url, limit: limit)
        do {
            return .success(try await withCheckedThrowingContinuation { continuation in
                receiver.start(continuation)
                body(receiver)
            })
        } catch { return .failure(error) }
    }

    @Test("chunks accumulate up to the limit")
    func chunked() async throws {
        let result = await run(limit: 6) { receiver in
            #expect(receiver.accept(response(200, length: 6)))
            #expect(receiver.append(Data("abc".utf8)) && receiver.append(Data("def".utf8)))
            receiver.finish(nil)
        }
        #expect(try result.get() == Data("abcdef".utf8))
    }

    @Test("a body beyond the limit is refused before it is buffered", arguments: [true, false])
    func oversized(declared: Bool) async throws {
        let result = await run(limit: 4) { receiver in
            if declared { #expect(!receiver.accept(response(200, length: 5))) }
            else {
                #expect(receiver.accept(response(200)))
                #expect(receiver.append(Data("abc".utf8)))
                #expect(!receiver.append(Data("de".utf8)))
            }
            receiver.finish(URLError(.cancelled))
        }
        #expect(throws: OpsError.self) { _ = try result.get() }
        if case .failure(let error as OpsError) = result { #expect(error.message.contains("maximum archive size")) }
    }

    @Test("redirects, errors and relocated responses are refused", arguments: [302, 404, 200])
    func wrongResponse(status: Int) async throws {
        let result = await run(limit: 4) { receiver in
            let elsewhere = status == 200 ? URL(string: "https://example.invalid/spec.zip")! : nil
            #expect(!receiver.accept(response(status, url: elsewhere)))
            #expect(!receiver.append(Data("a".utf8)))
            receiver.finish(URLError(.cancelled))
        }
        if case .failure(let error as OpsError) = result { #expect(error.message.contains("official URL")) }
        else { Issue.record("Expected a refusal") }
    }

    @Test("a completion that arrives before the continuation is installed is not lost")
    func finishBeforeStart() async throws {
        let receiver = OfficialSpecificationDownload.Receiver(url: url, limit: 4)
        #expect(receiver.accept(response(200)) && receiver.append(Data("ab".utf8)))
        receiver.finish(nil)
        let data = try await withCheckedThrowingContinuation { receiver.start($0) }
        #expect(data == Data("ab".utf8))
    }

    @Test("cancellation stays cancellation and transport failures name the override")
    func failures() async throws {
        let cancelled = await run(limit: 4) { $0.finish(URLError(.cancelled)) }
        #expect(throws: CancellationError.self) { _ = try cancelled.get() }
        let offline = await run(limit: 4) { $0.finish(URLError(.notConnectedToInternet)) }
        if case .failure(let error as OpsError) = offline { #expect(error.message.contains("PELLAR_OPENAPI_SPEC_PATH")) }
        else { Issue.record("Expected a configuration error") }
    }
}
