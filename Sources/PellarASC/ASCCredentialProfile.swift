import PellarCore
import Darwin
import Foundation

/// A portable, non-secret App Store Connect credential profile. The profile
/// contains only identifiers and an absolute path to separately protected key
/// material; private key bytes are never valid configuration fields.
struct ASCCredentialProfile: Sendable, Equatable {
    static let schemaVersion = "1.0.0"
    static let maximumByteCount = 65_536

    let identity: APICredentialIdentity
    let privateKeyPath: String

    static func load(from path: String) throws -> ASCCredentialProfile {
        guard path.hasPrefix("/"), URL(fileURLWithPath: path).standardized.path == path else {
            throw configurationError("ASC credential config path must be absolute and normalized.")
        }

        let data = try BoundedRegularFileReader.read(
            path: path,
            maximumByteCount: maximumByteCount,
            description: "ASC credential config"
        )
        let object: Any
        do {
            object = try JSONSerialization.jsonObject(with: data, options: [])
        } catch {
            throw configurationError("ASC credential config must be valid JSON.")
        }
        guard let dictionary = object as? [String: Any] else {
            throw configurationError("ASC credential config must be a JSON object.")
        }

        let expectedKeys: Set<String> = [
            "schemaVersion", "identity", "privateKeyPath",
        ]
        let actualKeys = Set(dictionary.keys)
        guard actualKeys == expectedKeys else {
            let missing = expectedKeys.subtracting(actualKeys).sorted()
            let unknown = actualKeys.subtracting(expectedKeys).sorted()
            var issues: [String] = []
            if !missing.isEmpty { issues.append("missing keys: \(missing.joined(separator: ", "))") }
            if !unknown.isEmpty { issues.append("unknown keys: \(unknown.joined(separator: ", "))") }
            throw configurationError(
                "ASC credential config keys are invalid (\(issues.joined(separator: "; ")))."
            )
        }

        func requiredString(_ key: String) throws -> String {
            guard let value = dictionary[key] as? String,
                  !value.isEmpty,
                  value == value.trimmingCharacters(in: .whitespacesAndNewlines) else {
                throw configurationError(
                    "ASC credential config \(key) must be a non-empty string without surrounding whitespace."
                )
            }
            return value
        }

        let version = try requiredString("schemaVersion")
        guard version == schemaVersion else {
            throw configurationError(
                "Unsupported ASC credential config schemaVersion \(version); expected \(schemaVersion)."
            )
        }
        let privateKeyPath = try requiredString("privateKeyPath")
        guard privateKeyPath.hasPrefix("/"),
              URL(fileURLWithPath: privateKeyPath).standardized.path == privateKeyPath else {
            throw configurationError(
                "ASC credential config privateKeyPath must be absolute and normalized."
            )
        }

        guard let identity = dictionary["identity"] as? [String: Any] else {
            throw configurationError("ASC credential config requires a typed identity object.")
        }
        return ASCCredentialProfile(
            identity: try JSONDecoder().decode(APICredentialIdentity.self, from: JSONSerialization.data(withJSONObject: identity)),
            privateKeyPath: privateKeyPath
        )
    }

    private static func configurationError(_ message: String) -> OpsError {
        OpsError(code: .configurationError, message: message)
    }
}

/// Reads a small regular file without following the final path component.
/// This is used for non-secret configuration and compatibility metadata; key
/// material retains its stricter ownership and permission checks at load time.
enum BoundedRegularFileReader {
    static func read(path: String, maximumByteCount: Int, description: String) throws -> Data {
        let descriptor = Darwin.open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else {
            throw OpsError(
                code: .configurationError,
                message: "\(description) at \(path) was not found or could not be opened without following a symbolic link."
            )
        }
        defer { Darwin.close(descriptor) }

        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0,
              metadata.st_mode & S_IFMT == S_IFREG else {
            throw OpsError(code: .configurationError, message: "\(description) must be a regular file.")
        }
        guard metadata.st_size >= 0, metadata.st_size <= maximumByteCount else {
            throw OpsError(
                code: .configurationError,
                message: "\(description) exceeds the 64 KiB safety limit."
            )
        }

        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4_096)
        while true {
            let count = buffer.withUnsafeMutableBytes { bytes in
                Darwin.read(descriptor, bytes.baseAddress, bytes.count)
            }
            if count == 0 { break }
            if count < 0 {
                if errno == EINTR { continue }
                throw OpsError(
                    code: .configurationError,
                    message: "\(description) changed or became unreadable during secure read."
                )
            }
            guard data.count + count <= maximumByteCount else {
                throw OpsError(
                    code: .configurationError,
                    message: "\(description) exceeds the 64 KiB safety limit."
                )
            }
            data.append(contentsOf: buffer.prefix(count))
        }
        return data
    }
}
