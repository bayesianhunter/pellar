import PellarCore
import Foundation
import Testing

@Suite("Envelope wire format (frozen by docs/contract.md)")
struct EnvelopeTests {
    @Test("success envelope golden bytes")
    func successGolden() {
        let envelope = Envelope.success(
            command: "pellar version",
            data: ["tool": "pellar", "version": "0.0.1"]
        )
        #expect(
            EnvelopeEncoding.encode(envelope) == #"{"command":"pellar version","contractVersion":"\#(ContractInfo.version)","data":{"tool":"pellar","version":"0.0.1"},"error":null,"ok":true}"#
        )
    }

    @Test("failure envelope golden bytes")
    func failureGolden() {
        let envelope = Envelope.failure(
            command: "pellar doctor",
            code: .notImplemented,
            message: "doctor is pending"
        )
        #expect(
            EnvelopeEncoding.encode(envelope) == #"{"command":"pellar doctor","contractVersion":"\#(ContractInfo.version)","data":null,"error":{"code":"not_implemented","message":"doctor is pending"},"ok":false}"#
        )
    }

    @Test("envelope is a single line")
    func singleLine() {
        let envelope = Envelope.success(
            command: "pellar version",
            data: ["nested": .array([1, true, "x", nil])]
        )
        #expect(!EnvelopeEncoding.encode(envelope).contains("\n"))
    }

    @Test("decoding rejects non-object top-level data")
    func rejectsNonObjectData() {
        let json = #"{"command":"x","contractVersion":"\#(ContractInfo.version)","data":[1,2],"error":null,"ok":true}"#
        #expect(throws: (any Error).self) {
            try JSONDecoder().decode(Envelope.self, from: Data(json.utf8))
        }
    }

    @Test("decoding rejects ok/error mismatches")
    func rejectsOkErrorMismatch() {
        let okWithError = #"{"command":"x","contractVersion":"\#(ContractInfo.version)","data":null,"error":{"code":"internal_error","message":"m"},"ok":true}"#
        let failureWithoutError = #"{"command":"x","contractVersion":"\#(ContractInfo.version)","data":null,"error":null,"ok":false}"#
        for json in [okWithError, failureWithoutError] {
            #expect(throws: (any Error).self) {
                try JSONDecoder().decode(Envelope.self, from: Data(json.utf8))
            }
        }
    }

    @Test("decoding rejects a failure that carries data")
    func rejectsFailureWithData() {
        let json = #"{"command":"x","contractVersion":"\#(ContractInfo.version)","data":{"leak":true},"error":{"code":"internal_error","message":"m"},"ok":false}"#
        #expect(throws: (any Error).self) {
            try JSONDecoder().decode(Envelope.self, from: Data(json.utf8))
        }
    }

    @Test("envelope round-trips through Codable")
    func roundTrip() throws {
        let original = Envelope.failure(
            command: "pellar reports doctor",
            code: .usageError,
            message: "bad flag"
        )
        let decoded = try JSONDecoder().decode(
            Envelope.self,
            from: Data(EnvelopeEncoding.encode(original).utf8)
        )
        #expect(decoded == original)
    }
}

@Suite("error.details (contract 0.2.0, additive)")
struct ErrorDetailsTests {
    @Test("failure envelope with details golden bytes")
    func detailsGolden() {
        let envelope = Envelope.failure(
            command: "pellar builds list",
            code: .rateLimited,
            message: "rate limit",
            details: ["httpStatus": 429, "retryAfterSeconds": 30]
        )
        #expect(
            EnvelopeEncoding.encode(envelope) == #"{"command":"pellar builds list","contractVersion":"\#(ContractInfo.version)","data":null,"error":{"code":"rate_limited","details":{"httpStatus":429,"retryAfterSeconds":30},"message":"rate limit"},"ok":false}"#
        )
    }

    @Test("details key is omitted entirely when absent")
    func detailsOmittedWhenNil() {
        let encoded = EnvelopeEncoding.encode(
            Envelope.failure(command: "x", code: .internalError, message: "m")
        )
        #expect(!encoded.contains("details"))
    }

    @Test("details round-trips through Codable")
    func detailsRoundTrip() throws {
        let original = Envelope.failure(
            command: "pellar doctor",
            code: .configurationError,
            message: "missing key",
            details: ["missing": .array(["keyId"]), "nested": .object(["a": 1])]
        )
        let decoded = try JSONDecoder().decode(
            Envelope.self,
            from: Data(EnvelopeEncoding.encode(original).utf8)
        )
        #expect(decoded == original)
    }

    @Test("decoding rejects non-object details")
    func rejectsNonObjectDetails() {
        let json = #"{"command":"x","contractVersion":"\#(ContractInfo.version)","data":null,"error":{"code":"internal_error","details":[1],"message":"m"},"ok":false}"#
        #expect(throws: (any Error).self) {
            try JSONDecoder().decode(Envelope.self, from: Data(json.utf8))
        }
    }
}

@Suite("Secret redaction")
struct SecretVaultTests {
    private final class CapturedLines: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [String] = []

        func append(_ line: String) {
            lock.lock()
            defer { lock.unlock() }
            storage.append(line)
        }

        var lines: [String] {
            lock.lock()
            defer { lock.unlock() }
            return storage
        }
    }

    @Test("registered secrets are replaced in both channels")
    func redactsRegisteredSecrets() {
        let vault = SecretVault()
        vault.register("super-secret-token-value")
        let captured = CapturedLines()
        let wrapped = OutputChannels(
            out: { captured.append($0) },
            err: { captured.append($0) }
        ).redacting(with: vault)
        wrapped.out(#"{"token":"super-secret-token-value"}"#)
        wrapped.err("failed with super-secret-token-value")
        #expect(captured.lines == [#"{"token":"[REDACTED]"}"#, "failed with [REDACTED]"])
    }

    @Test("multi-line PEM material is redacted line by line inside a single-line envelope")
    func redactsPEMLines() {
        let vault = SecretVault()
        let pem = """
            -----BEGIN PRIVATE KEY-----
            MIGTAgEAMBMGByqGSM49AgEGCCqGSM49AwEH
            BG0wawIBAQQgFAKEBODYFAKEBODYFAKEBODY
            -----END PRIVATE KEY-----
            """
        vault.register(pem)
        let line = #"{"leak":"MIGTAgEAMBMGByqGSM49AgEGCCqGSM49AwEH"}"#
        #expect(vault.redact(line) == #"{"leak":"[REDACTED]"}"#)
        #expect(vault.redact("clean line") == "clean line")
    }

    @Test("short fragments and PEM markers are not registered")
    func ignoresShortAndMarkers() {
        let vault = SecretVault()
        vault.register("short")
        vault.register("-----BEGIN PRIVATE KEY-----")
        #expect(vault.redact("short -----BEGIN PRIVATE KEY-----") == "short -----BEGIN PRIVATE KEY-----")
    }

    @Test("explicit short credentials are redacted")
    func redactsExplicitShortCredential() {
        let vault = SecretVault()
        vault.registerSensitive("123456")
        #expect(vault.redact("password=123456") == "password=[REDACTED]")
    }

    @Test("a short credential never rewrites the surrounding stable JSON")
    func shortCredentialDoesNotCorruptEnvelope() {
        let vault = SecretVault()
        vault.registerSensitive("test")
        vault.registerSensitive("2026")
        let envelope = #"{"testFlight":{"demoAccountName":"test"},"createdAt":"2026-08-12T00:00:00Z"}"#
        #expect(
            vault.redact(envelope)
                == #"{"createdAt":"[REDACTED]-08-12T00:00:00Z","testFlight":{"demoAccountName":"[REDACTED]"}}"#
        )
    }

    @Test("credentials that look like JSON literals never corrupt the envelope")
    func jsonLiteralCredentialsPreserveEnvelope() throws {
        let vault = SecretVault()
        vault.registerSensitive("true")
        vault.registerSensitive("null")
        vault.registerSensitive("0")
        vault.registerSensitive("12345678")
        let envelope = #"{"data":{"count":0,"large":12345678,"label":"true","missing":null},"ok":true}"#
        let redacted = vault.redact(envelope)

        #expect(
            redacted
                == #"{"data":{"count":0,"label":"[REDACTED]","large":12345678,"missing":null},"ok":true}"#
        )
        _ = try JSONDecoder().decode(JSONValue.self, from: Data(redacted.utf8))
    }

    @Test("a short credential inside a longer identifier is left intact")
    func shortCredentialInsideIdentifier() {
        let vault = SecretVault()
        vault.registerSensitive("bcde")
        #expect(vault.redact(#"{"planHash":"abcdef01"}"# ) == #"{"planHash":"abcdef01"}"#)
    }

    @Test("a short credential is redacted even where occurrences overlap")
    func shortCredentialOverlappingOccurrences() {
        let vault = SecretVault()
        vault.registerSensitive("9-9")
        // The overlapping occurrence at index 3 is isolated and must still be redacted.
        #expect(vault.redact("x9-9-9") == "x9-[REDACTED]")
        #expect(vault.redact("9-9-9-9") == "[REDACTED]-[REDACTED]")
    }
}
