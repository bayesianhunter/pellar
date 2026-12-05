import Foundation
import PellarCore
import PellarExecution
import Testing

@Suite("Read-only Sentry onboarding probe")
struct SentrySetupProbeTests {
    let requirement = ReleasePlan.CrashSymbolsRequirement(
        provider: .sentry, organization: "example-org", project: "sample-ios", regionURL: "https://us.sentry.io")

    @Test("an empty project is verified by a GET to its exact region with a private bearer token")
    func verifiesReadAccess() async throws {
        try await SentrySetupProbe.verify(requirement, loader: { service in
            #expect(service == "com.pellar.sentry.example-org")
            return Data("synthetic-onboarding-token".utf8)
        }, fetch: { request in
            #expect(request.httpMethod == "GET")
            #expect(request.url?.absoluteString == "https://us.sentry.io/api/0/projects/example-org/sample-ios/files/dsyms/?per_page=1")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer synthetic-onboarding-token")
            return (Data("[]".utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        })
    }

    @Test("provider failures retain status without leaking response content", arguments: [401, 403, 404, 500])
    func rejectsProviderFailure(status: Int) async {
        do {
            try await SentrySetupProbe.verify(requirement, loader: { _ in Data("synthetic-onboarding-token".utf8) }, fetch: { request in
                (Data("private-response-must-not-appear".utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
            })
            Issue.record("expected probe failure")
        } catch {
            #expect((error as? OpsError)?.details?["httpStatus"] == .int(status))
            #expect(!String(describing: error).contains("private-response-must-not-appear"))
        }
    }

    @Test("a malformed success response is not verified")
    func rejectsMalformedResponse() async {
        await #expect(throws: OpsError.self) {
            try await SentrySetupProbe.verify(requirement, loader: { _ in Data("synthetic-token".utf8) }, fetch: { request in
                (Data("{}".utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            })
        }
    }
}
