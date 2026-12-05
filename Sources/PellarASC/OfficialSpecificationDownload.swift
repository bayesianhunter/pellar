import Foundation
import PellarCore

public enum OfficialSpecificationDownload {
    @TaskLocal public static var fetch: (@Sendable (URL) async throws -> Data)?

    public static func load() async throws -> (catalog: OfficialAPICatalog, downloaded: Bool) {
        let source = try await OfficialAPISpecificationSource.resolve(download: fetch ?? download)
        return (try OfficialAPICatalog.withSpecification(source), source.downloaded)
    }

    private static func download(_ url: URL) async throws -> Data {
        let config = StatelessHTTP.configuration
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 45
        let receiver = Receiver(url: url, limit: OfficialAPISpecificationSource.maximumArchiveBytes)
        let session = URLSession(configuration: config, delegate: receiver, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let task = session.dataTask(with: url)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                receiver.start(continuation)
                task.resume()
            }
        } onCancel: { task.cancel() }
    }

    static func failure(_ message: String) -> OpsError { .init(code: .configurationError, message: message) }
    static let unavailable = failure("Could not download the Apple OpenAPI specification. Check access to developer.apple.com or set PELLAR_OPENAPI_SPEC_PATH to a local copy of Apple's JSON.")
    static let wrongResponse = failure("Apple did not return the OpenAPI download at its official URL.")
    static let oversized = failure("Apple OpenAPI download exceeds the maximum archive size.")

    /// Accumulates the response body in delegate-sized chunks, rejecting redirects, a non-200 or relocated response
    /// and any body beyond `limit` before buffering it.
    final class Receiver: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let url: URL
        private let limit: Int
        private let lock = NSLock()
        private var body = Data()
        private var refusal: OpsError?
        private var continuation: CheckedContinuation<Data, any Error>?
        private var outcome: Result<Data, any Error>?

        init(url: URL, limit: Int) { self.url = url; self.limit = limit }

        /// Resumes at once when the task already finished, so an early completion is never lost.
        func start(_ continuation: CheckedContinuation<Data, any Error>) {
            let finished: Result<Data, any Error>? = lock.withLock {
                if outcome == nil { self.continuation = continuation }
                return outcome
            }
            if let finished { continuation.resume(with: finished) }
        }

        func accept(_ response: URLResponse) -> Bool {
            lock.withLock {
                guard let http = response as? HTTPURLResponse, http.statusCode == 200, http.url == url else {
                    refusal = OfficialSpecificationDownload.wrongResponse; return false
                }
                guard response.expectedContentLength <= Int64(limit) else { refusal = OfficialSpecificationDownload.oversized; return false }
                if response.expectedContentLength > 0 { body.reserveCapacity(Int(response.expectedContentLength)) }
                return true
            }
        }

        func append(_ chunk: Data) -> Bool {
            lock.withLock {
                guard refusal == nil else { return false }
                guard chunk.count <= limit - body.count else { refusal = OfficialSpecificationDownload.oversized; return false }
                body.append(chunk)
                return true
            }
        }

        func finish(_ error: (any Error)?) {
            let result: Result<Data, any Error>
            if let refusal = lock.withLock({ refusal }) { result = .failure(refusal) }
            else if let error {
                result = .failure((error as? URLError)?.code == .cancelled ? CancellationError() : OfficialSpecificationDownload.unavailable)
            } else { result = .success(lock.withLock { body }) }
            let waiting: CheckedContinuation<Data, any Error>? = lock.withLock {
                guard outcome == nil else { return nil }
                outcome = result
                defer { continuation = nil }
                return continuation
            }
            waiting?.resume(with: result)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
            completionHandler(accept(response) ? .allow : .cancel)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            if !append(data) { dataTask.cancel() }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
            finish(error)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }
}
