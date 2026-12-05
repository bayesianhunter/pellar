import Foundation
import PellarCore
@testable import PellarExecution
import Testing

@Suite("Stable Keychain credential reads")
struct KeychainSecretReaderTests {
    actor Calls {
        var values: [String] = []
        func record(_ value: String) { values.append(value) }
    }

    @Test("concurrent and repeated reads share one lookup per exact service and account")
    func coalescesReads() async throws {
        let calls = Calls()
        let reader = KeychainSecretReader { service, account in
            await calls.record(service + ":" + account)
            return Data("synthetic".utf8)
        }
        async let first = reader.read(service: "service-a", account: "account-a")
        async let second = reader.read(service: "service-a", account: "account-a")
        _ = try await (first, second)
        _ = try await reader.read(service: "service-a", account: "account-a")
        _ = try await reader.read(service: "service-b", account: "account-a")
        _ = try await reader.read(service: "service-a", account: "account-b")
        #expect(await calls.values == ["service-a:account-a", "service-b:account-a", "service-a:account-b"])
    }

    @Test("denial is retained for this invocation so polling cannot prompt again")
    func denialDoesNotLoop() async {
        let calls = Calls()
        let reader = KeychainSecretReader { service, _ in
            await calls.record(service)
            throw OpsError(code: .configurationError, message: "denied")
        }
        for _ in 0..<3 {
            await #expect(throws: OpsError.self) {
                try await reader.read(service: "service-a", account: "account-a")
            }
        }
        #expect(await calls.values.count == 1)
    }

    @Test("system command arguments contain only an exact locator and no shell")
    func exactArguments() {
        #expect(KeychainSecretReader.arguments(service: "service with spaces", account: "account-a")
            == ["find-generic-password", "-s", "service with spaces", "-a", "account-a", "-g"])
    }

    @Test("decode the tool's quoted and hex password forms exactly, including non-ASCII and hex-looking values")
    func exactPayload() throws {
        func decoded(_ diagnostics: String) throws -> String {
            String(decoding: try KeychainSecretReader.payload(Data(diagnostics.utf8)), as: UTF8.self)
        }
        // Shapes printed by `security find-generic-password -g` on macOS.
        #expect(try decoded("password: \"{\"name\":\"demo\",\"password\":\"x\"}\"\nkeychain: \"/k\"\n")
            == #"{"name":"demo","password":"x"}"#)
        #expect(try decoded("password: \"deadbeef\"\n") == "deadbeef")
        #expect(try decoded("password: \" lead and trail \"\n") == " lead and trail ")
        #expect(try decoded("password: 0x7B226E616D65223A2264656D6F222C2270617373776F7264223A2270C3A4737377C3B67264227D  \"{...}\"\n")
            == #"{"name":"demo","password":"pässwörd"}"#)
        #expect(try decoded("password: 0xE5AF86E7A081313233  \"\\345\\257\"\n") == "密码123")
        #expect(try decoded("password: 0x615C62  \"a\\134b\"\n") == #"a\b"#)
        #expect(try decoded("password: 0x6C696E650A6E657874  \"line\\nnext\"\n") == "line\nnext")
    }

    @Test("reject missing, empty, malformed or oversized password output")
    func rejectedPayload() {
        for diagnostics in ["", "keychain: \"/k\"\n", "password: \n", "password: <NULL>\n", "password: \"\"\n",
                            "password: 0x\n", "password: 0xABC  \"x\"\n", "password: 0xZZ  \"x\"\n",
                            "password: \"" + String(repeating: "a", count: 65_537) + "\"\n"] {
            #expect(throws: OpsError.self) { try KeychainSecretReader.payload(Data(diagnostics.utf8)) }
        }
    }

    @Test("a cancelled caller cancels its pending credential read")
    func cancellation() async throws {
        let started = AsyncStream<Void>.makeStream()
        let reader = KeychainSecretReader { _, _ in
            started.continuation.yield(())
            started.continuation.finish()
            try await Task.sleep(for: .seconds(30))
            return Data("unused".utf8)
        }
        let task = Task { try await reader.read(service: "service-a", account: "account-a") }
        for await _ in started.stream { break }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    @Test("a cancelled lookup is not retained, so a later caller reads again")
    func cancellationIsNotCached() async throws {
        let calls = Calls()
        let started = AsyncStream<Void>.makeStream()
        let reader = KeychainSecretReader { service, _ in
            await calls.record(service)
            if await calls.values.count == 1 {
                started.continuation.yield(())
                try await Task.sleep(for: .seconds(30))
            }
            return Data("synthetic".utf8)
        }
        let task = Task { try await reader.read(service: "service-a", account: "account-a") }
        for await _ in started.stream { break }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(try await reader.read(service: "service-a", account: "account-a") == Data("synthetic".utf8))
        #expect(await calls.values.count == 2)
    }
}
