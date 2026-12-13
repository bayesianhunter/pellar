import CryptoKit
import Darwin
import Foundation
import PellarCore

package struct AdsIdentifiers: Equatable, Sendable {
    package let client: String
    package let team: String
    package let key: String

    package init(client: String, team: String, key: String) throws {
        guard client.hasPrefix("SEARCHADS."), team.hasPrefix("SEARCHADS."),
              client != "SEARCHADS.", team != "SEARCHADS.",
              [client, team, key].allSatisfy({
                  $0.utf8.count <= 256 && $0.wholeMatch(of: /[A-Za-z0-9._-]+/) != nil && !Self.labels.contains($0)
              }) else { throw Self.invalid }
        self.client = client
        self.team = team
        self.key = key
    }

    private static let labels = ["clientId", "teamId", "keyId"]
    private static var invalid: OpsError {
        OpsError(code: .configurationError, message:
            "Copy the complete Apple Ads clientId, teamId and keyId block. Keep each label once with its value on the same or next line. Nothing was saved.")
    }

    package init(block: String) throws {
        guard block.utf8.count <= 16_384 else { throw Self.invalid }
        // Apple Ads can copy the labels and values onto separate lines.
        let fields = block.split { $0.isWhitespace || $0 == "\u{feff}" || ":=：".contains($0) }.map(String.init)
        guard fields.count == 6 else { throw Self.invalid }
        var ids: [String: String] = [:]
        for i in stride(from: 0, to: fields.count, by: 2) {
            guard Self.labels.contains(fields[i]), ids[fields[i]] == nil else { throw Self.invalid }
            ids[fields[i]] = fields[i + 1]
        }
        guard let client = ids["clientId"], let team = ids["teamId"], let key = ids["keyId"] else { throw Self.invalid }
        try self.init(client: client, team: team, key: key)
    }
}

package struct AdsProfile: Equatable, Sendable {
    package let privateKeyPath: String
    package let publicKeySHA256: String
    package var identifiers: AdsIdentifiers?

    package init(privateKeyPath: String, publicKeySHA256: String, identifiers: AdsIdentifiers?) {
        self.privateKeyPath = privateKeyPath
        self.publicKeySHA256 = publicKeySHA256
        self.identifiers = identifiers
    }

    private static var invalid: OpsError {
        OpsError(code: .configurationError,
            message: "Check the owner-private Apple Ads P-256 key and matching registration. Restore the original files or choose a new profile. No keys were replaced.")
    }

    private static func read(_ path: String, secret: Bool = false) throws -> String? {
        do {
            guard let bytes = try SecureLocalFile.readBoundedRegularFileIfPresent(at: path,
                maximumBytes: 16_384, requiresPrivateOwnership: secret, subject: "Apple Ads credentials")
            else { return nil }
            guard let text = String(data: bytes, encoding: .utf8) else { throw invalid }
            return text
        } catch { throw invalid }
    }

    private static func load(_ path: String) throws -> P256.Signing.PrivateKey {
        guard let pem = try read(path, secret: true),
              let key = try? P256.Signing.PrivateKey(pemRepresentation: pem) else { throw invalid }
        return key
    }

    private static func fingerprint(_ key: P256.Signing.PrivateKey) -> String {
        SHA256.hash(data: key.publicKey.rawRepresentation).map { String(format: "%02x", $0) }.joined()
    }

    func privateKey() throws -> P256.Signing.PrivateKey {
        let key = try Self.load(privateKeyPath)
        guard Self.fingerprint(key) == publicKeySHA256 else { throw Self.invalid }
        return key
    }

    package func publicKey() throws -> String { try privateKey().publicKey.pemRepresentation }

    private static func keyExists(_ path: String) throws -> Bool {
        var info = stat()
        if lstat(path, &info) != 0 {
            if errno == ENOENT { return false }
            throw OpsError(code: .configurationError, message: "Cannot inspect the key at \(path). Check access to its directory.")
        }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
              info.st_mode & 0o077 == 0 else {
            throw OpsError(code: .configurationError,
                message: "Check \(path). Use a regular private key owned by this user with mode 0600. No files were changed.")
        }
        return true
    }

    private static func checkPhysicalPath(_ root: URL) throws {
        var parent = root
        var info = stat()
        while parent.path != "/" {
            if lstat(parent.path, &info) == 0 {
                guard info.st_mode & S_IFMT == S_IFDIR || ["/var", "/tmp"].contains(parent.path) else {
                    throw OpsError(code: .configurationError, message: "Use a physical directory for Apple Ads keys. Check \(parent.path).")
                }
            } else if errno != ENOENT { throw invalid }
            parent.deleteLastPathComponent()
        }
    }

    private enum DirectoryUse { case inspect, create, existing }

    private static func checkDirectory(_ root: URL, use: DirectoryUse) throws {
        try checkPhysicalPath(root)
        if use == .create {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
        }
        try checkPermissions(root, allowMissing: use == .inspect)
    }

    private static func checkPermissions(_ root: URL, allowMissing: Bool = false) throws {
        var info = stat()
        let result = lstat(root.path, &info)
        if allowMissing, result != 0, errno == ENOENT { return }
        guard result == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid() else {
            throw OpsError(code: .configurationError, message: "Check \(root.path). The private key directory must exist and belong to this user.")
        }
        guard info.st_mode & (S_IRWXG | S_IRWXO) == 0 else {
            throw OpsError(code: .configurationError,
                message: "The private key directory \(root.path) must be private. With the owner's approval, apply chmod 700 to that directory and retry. Permissions were not changed.")
        }
    }

    package static func inspectKey(at path: String) throws -> Bool {
        try checkDirectory(URL(fileURLWithPath: path).deletingLastPathComponent(), use: .inspect)
        return try keyExists(path)
    }

    package static func hasLegacyKey(in directory: String, required: Bool) throws -> Bool {
        let root = URL(fileURLWithPath: directory, isDirectory: true)
        let path = root.appendingPathComponent("private-key.pem").path
        guard try keyExists(path) else {
            if required {
                throw OpsError(code: .configurationError, message: "No private key at \(path). Restore the original key or select a directory containing it.")
            }
            return false
        }
        try checkDirectory(root, use: .existing)
        return true
    }

    package static func prepare(path: String, generate: Bool) throws -> Self {
        try checkDirectory(URL(fileURLWithPath: path).deletingLastPathComponent(), use: generate ? .create : .existing)
        if generate {
            let key = P256.Signing.PrivateKey()
            guard try SecureLocalFile.publishPrivate(Data((key.pemRepresentation + "\n").utf8),
                at: path, replacingExisting: false) else { throw invalid }
            return Self(privateKeyPath: path, publicKeySHA256: fingerprint(key), identifiers: nil)
        }
        return Self(privateKeyPath: path, publicKeySHA256: fingerprint(try load(path)), identifiers: nil)
    }

    package static func legacy(directory: String) throws -> Self {
        guard !directory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw OpsError(code: .usageError, message: "Choose a nonempty Apple Ads credentials directory.")
        }
        let root = URL(fileURLWithPath: directory, isDirectory: true)
        try checkDirectory(root, use: .existing)
        let path = root.appendingPathComponent("private-key.pem").path
        let key = try load(path)
        if let pem = try read(root.appendingPathComponent("public-key.pem").path) {
            guard let saved = try? P256.Signing.PublicKey(pemRepresentation: pem),
                  saved.rawRepresentation == key.publicKey.rawRepresentation else { throw invalid }
        }
        let text = try read(root.appendingPathComponent("identifiers.txt").path) ?? ""
        let ids = text.allSatisfy(\.isWhitespace) ? nil : try AdsIdentifiers(block: text)
        return Self(privateKeyPath: path, publicKeySHA256: fingerprint(key), identifiers: ids)
    }
}
