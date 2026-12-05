import Foundation

/// Redacts registered secrets from every output line after serialization.
/// A second line of defense: no code path may emit secret material on purpose.
public final class SecretVault: @unchecked Sendable {
    /// Shorter fragments (a key ID, "true") would mangle legitimate output.
    public static let minimumSecretLength = 8

    private let lock = NSLock()
    private var secrets: Set<String> = []
    /// May be short or look like JSON literals, so JSON output is redacted only
    /// inside string values; a password `true` must not corrupt the envelope.
    private var sensitiveValues: Set<String> = []

    public init() {}

    /// Also registers each line of multi-line material (PEM): the envelope is
    /// one JSON line, so only the base64 body lines can match.
    public func register(_ secret: String) {
        var candidates = [secret]
        if secret.contains("\n") {
            candidates.append(
                contentsOf: secret.split(whereSeparator: \.isNewline).map(String.init)
            )
        }
        lock.lock()
        defer { lock.unlock() }
        for candidate in candidates {
            let trimmed = candidate.trimmingCharacters(in: .whitespaces)
            guard trimmed.count >= Self.minimumSecretLength, !trimmed.hasPrefix("-----") else {
                continue
            }
            secrets.insert(trimmed)
        }
    }

    /// Bypasses `minimumSecretLength`; only for values already known to be secrets.
    public func registerSensitive(_ secret: String) {
        guard !secret.isEmpty else { return }
        lock.lock()
        sensitiveValues.insert(secret)
        lock.unlock()
    }

    public func redact(_ line: String) -> String {
        redact(line, preservingJSON: true)
    }

    package func redact(_ line: String, preservingJSON: Bool) -> String {
        lock.lock()
        let snapshot = secrets
        let sensitiveSnapshot = sensitiveValues
        lock.unlock()
        var result = line
        // Longest first so a fragment never partially redacts a longer secret.
        for secret in snapshot.sorted(by: { $0.count > $1.count }) where result.contains(secret) {
            result = result.replacingOccurrences(of: secret, with: "[REDACTED]")
        }
        return Self.redactingSensitiveValues(sensitiveSnapshot, in: result, preservingJSON: preservingJSON)
    }

    /// JSON is decoded first so booleans, nulls and numbers are never replaced
    /// with an unquoted marker.
    private static func redactingSensitiveValues(_ secrets: Set<String>, in line: String, preservingJSON: Bool) -> String {
        let ordered = secrets.sorted(by: { $0.count > $1.count })
        guard !ordered.isEmpty else { return line }
        if preservingJSON, let data = line.data(using: .utf8),
           let value = try? JSONDecoder().decode(JSONValue.self, from: data) {
            var changed = false
            let redacted = redactingStringValues(in: value, secrets: ordered, changed: &changed)
            guard changed else { return line }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            guard let encoded = try? encoder.encode(redacted),
                  let result = String(data: encoded, encoding: .utf8) else {
                // Valid original JSON is safer than a malformed, partially redacted line.
                return line
            }
            return result
        }
        var result = line
        for secret in ordered {
            result = replacingSensitiveValue(secret, in: result)
        }
        return result
    }

    private static func redactingStringValues(
        in value: JSONValue,
        secrets: [String],
        changed: inout Bool
    ) -> JSONValue {
        switch value {
        case .null, .bool, .int, .double:
            return value
        case .string(let original):
            var redacted = original
            for secret in secrets {
                redacted = replacingSensitiveValue(secret, in: redacted)
            }
            if redacted != original { changed = true }
            return .string(redacted)
        case .array(let values):
            return .array(values.map {
                redactingStringValues(in: $0, secrets: secrets, changed: &changed)
            })
        case .object(let values):
            return .object(values.mapValues {
                redactingStringValues(in: $0, secrets: secrets, changed: &changed)
            })
        }
    }

    private static func replacingSensitiveValue(_ secret: String, in value: String) -> String {
        if secret.count >= minimumSecretLength {
            return value.replacingOccurrences(of: secret, with: "[REDACTED]")
        }
        return replacingAtTokenBoundaries(secret, in: value)
    }

    /// Replaces `secret` only where neither neighbour is alphanumeric, so
    /// `test` redacts `"password":"test"` but leaves `"testFlight"` and a hex
    /// digest that merely contains those characters intact.
    private static func replacingAtTokenBoundaries(_ secret: String, in line: String) -> String {
        guard !secret.isEmpty else { return line }
        var result = ""
        var remainder = Substring(line)
        while let found = remainder.range(of: secret) {
            let leading = found.lowerBound == remainder.startIndex
                ? result.last
                : remainder[remainder.index(before: found.lowerBound)]
            let trailing = found.upperBound == remainder.endIndex
                ? nil
                : remainder[found.upperBound]
            let isolated = !(leading?.isAlphanumericASCII ?? false)
                && !(trailing?.isAlphanumericASCII ?? false)
            result += remainder[remainder.startIndex..<found.lowerBound]
            if isolated {
                result += "[REDACTED]"
                remainder = remainder[found.upperBound...]
            } else {
                // Advance one character: an overlapping later occurrence may be
                // isolated (`9-9` in `x9-9-9` is, at index 3).
                let next = remainder.index(after: found.lowerBound)
                result += remainder[found.lowerBound..<next]
                remainder = remainder[next...]
            }
        }
        result += remainder
        return result
    }
}

private extension Character {
    var isAlphanumericASCII: Bool { isASCII && (isLetter || isNumber) }
}

extension OutputChannels {
    public func redacting(with vault: SecretVault) -> OutputChannels {
        OutputChannels(
            out: { [out] line in out(vault.redact(line)) },
            err: { [err] line in err(vault.redact(line)) }
        )
    }
}
