import CryptoKit
import Darwin
import Foundation

/// Keeps the offline Core catalog independent of credentials and the ASC module.
public enum OfficialAPIOverrides {
    @TaskLocal public static var environment: [String: String]?
    @TaskLocal public static var catalog: OfficialAPICatalog?
    @TaskLocal public static var downloaded = false
    static var effectiveEnvironment: [String: String] {
        environment ?? ProcessInfo.processInfo.environment
    }
}

struct OfficialAPISpecificationLock: Decodable {
    let schemaVersion: String
    let specVersion: String
    let specSHA256: String
    let sourceURL: String

    static func decode(_ data: Data) throws -> Self {
        do {
            let value = try JSONDecoder().decode(Self.self, from: data)
            guard value.schemaVersion == PellarSchemaVersion.v1, !value.specVersion.isEmpty,
                  OfficialAPISpecificationSource.isDigest(value.specSHA256),
                  value.sourceURL == "https://developer.apple.com/sample-code/app-store-connect/app-store-connect-openapi-specification.zip"
            else { throw OfficialAPISpecificationSource.invalid("Official specification lock is invalid.") }
            return value
        } catch let error as OpsError { throw error }
        catch { throw OfficialAPISpecificationSource.invalid("Official specification lock could not be decoded.") }
    }

    func matches(_ data: Data, sha256: String) -> Bool {
        struct Document: Decodable { struct Info: Decodable { let version: String }; let info: Info }
        return sha256 == specSHA256 && (try? JSONDecoder().decode(Document.self, from: data))?.info.version == specVersion
    }
}

/// Bytes other than the pinned ones are usable only through per-operation and per-schema fingerprints.
public struct OfficialAPISpecification: Sendable {
    public enum Origin: String, Sendable { case explicitPath = "explicit_path", cache, download }
    public let bytes: Data
    public let sha256: String
    public let pinned: Bool
    public let origin: Origin
    public var downloaded: Bool { origin == .download }
}

public enum OfficialAPISpecificationSource {
    static let environmentKey = "PELLAR_OPENAPI_SPEC_PATH"
    public static let maximumArchiveBytes = 32 * 1024 * 1024
    /// A cached newer file is re-checked against Apple after this age, so a corrected or reverted file is picked up.
    static let refreshInterval: TimeInterval = 24 * 60 * 60

    public static func verifiesCacheFile(named name: String, bytes: Data) throws -> Bool {
        let lock = try OfficialAPISpecificationLock.decode(EmbeddedOfficialAPI.read("openapi-lock.json"))
        if name == lock.specSHA256 + ".json" { return lock.matches(bytes, sha256: sha256(bytes)) }
        return name == lock.specSHA256 + ".compatible-cache" && Cache.compatibleRecord(bytes, lock: lock) != nil
    }

    public static func resolve(download: (URL) async throws -> Data) async throws -> OfficialAPISpecification {
        let lock = try OfficialAPISpecificationLock.decode(EmbeddedOfficialAPI.read("openapi-lock.json"))
        return try await resolve(lock: lock, environment: OfficialAPIOverrides.effectiveEnvironment, download: download)
    }

    static func resolve(lock: OfficialAPISpecificationLock, environment: [String: String],
                        download: (URL) async throws -> Data) async throws -> OfficialAPISpecification {
        if let explicit = try explicit(lock: lock, environment: environment) { return explicit }
        let cache = try Cache(lock: lock, environment: environment)
        if let cached = cache.read() {
            guard let refreshPath = cached.refreshPath,
                  cache.age(of: refreshPath).map({ $0 >= refreshInterval }) ?? true else { return cached.specification }
            if let refreshed = try? await fetch(lock: lock, cache: cache, download: download) { return refreshed }
            cache.deferRefresh(at: refreshPath)
            return cached.specification
        }
        return try await fetch(lock: lock, cache: cache, download: download)
    }

    private static func fetch(lock: OfficialAPISpecificationLock, cache: Cache,
                              download: (URL) async throws -> Data) async throws -> OfficialAPISpecification {
        let bytes = try OfficialSpecificationArchive.extract(await download(URL(string: lock.sourceURL)!))
        let hash = sha256(bytes)
        let pinned = lock.matches(bytes, sha256: hash)
        guard pinned || isOpenAPIDocument(bytes) else {
            throw invalid("Apple's OpenAPI download is not a specification this Pellar release can verify. Upgrade Pellar, or set PELLAR_OPENAPI_SPEC_PATH to the pinned JSON (SHA-256 \(lock.specSHA256)).")
        }
        try cache.publish(bytes, sha256: hash, pinned: pinned)
        return .init(bytes: bytes, sha256: hash, pinned: pinned, origin: .download)
    }

    /// Explicit or cached bytes only; never downloads.
    static func local(lock: OfficialAPISpecificationLock) throws -> OfficialAPISpecification {
        if let local = try cached(lock: lock) { return local }
        throw invalid("The Apple OpenAPI specification is not cached. Run a schema-dependent pellar command while online, or set PELLAR_OPENAPI_SPEC_PATH to a local copy of Apple's JSON.")
    }

    static func cached(lock: OfficialAPISpecificationLock) throws -> OfficialAPISpecification? {
        let environment = OfficialAPIOverrides.effectiveEnvironment
        if let explicit = try explicit(lock: lock, environment: environment) { return explicit }
        return try Cache(lock: lock, environment: environment).read()?.specification
    }

    private static func explicit(lock: OfficialAPISpecificationLock, environment: [String: String]) throws -> OfficialAPISpecification? {
        guard let path = environment[environmentKey] else { return nil }
        guard path.hasPrefix("/") else { throw invalid("PELLAR_OPENAPI_SPEC_PATH must name an absolute local JSON file.") }
        let bytes = try readRegular(URL(fileURLWithPath: path), maximumBytes: OfficialAPIResources.maximumDecodedBytes)
        let hash = sha256(bytes)
        if lock.matches(bytes, sha256: hash) { return .init(bytes: bytes, sha256: hash, pinned: true, origin: .explicitPath) }
        guard hash != lock.specSHA256, isOpenAPIDocument(bytes) else {
            throw invalid("PELLAR_OPENAPI_SPEC_PATH must name Apple's App Store Connect OpenAPI JSON: \(path)")
        }
        return .init(bytes: bytes, sha256: hash, pinned: false, origin: .explicitPath)
    }

    /// A single atomically replaced file binds a compatible snapshot to its checksum.
    private struct Cache {
        let directory: String
        let lock: OfficialAPISpecificationLock
        var pinnedFile: String { directory + "/" + lock.specSHA256 + ".json" }
        var compatibleFile: String { directory + "/" + lock.specSHA256 + ".compatible-cache" }
        var legacyPointer: String { directory + "/" + lock.specSHA256 + ".compatible" }

        init(lock: OfficialAPISpecificationLock, environment: [String: String]) throws {
            guard let home = environment["HOME"], home.hasPrefix("/"), !home.contains("\0"),
                  let resolved = realpath(home, nil) else {
                throw invalid("An accessible absolute HOME is required for the Apple OpenAPI cache.")
            }
            defer { free(resolved) }
            var info = stat()
            guard stat(resolved, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else {
                throw invalid("HOME must be an accessible directory for the Apple OpenAPI cache. Set HOME, or set PELLAR_OPENAPI_SPEC_PATH to a local copy of Apple's JSON.")
            }
            let root = String(cString: resolved)
            directory = (root == "/" ? "" : root) + "/Library/Caches/Pellar/OfficialAPI"
            self.lock = lock
        }

        func read() -> (specification: OfficialAPISpecification, refreshPath: String?)? {
            if let bytes = file(pinnedFile), lock.matches(bytes, sha256: sha256(bytes)) {
                return (.init(bytes: bytes, sha256: lock.specSHA256, pinned: true, origin: .cache), nil)
            }
            if let record = file(compatibleFile, maximumBytes: OfficialAPIResources.maximumDecodedBytes + 65),
               let specification = Self.compatibleRecord(record, lock: lock) {
                return (specification, compatibleFile)
            }
            guard let pointer = file(legacyPointer, maximumBytes: 64), let hash = String(data: pointer, encoding: .utf8),
                  isDigest(hash), let bytes = file(directory + "/" + hash + ".json"),
                  let specification = Self.compatible(bytes: bytes, hash: hash, lock: lock) else { return nil }
            return (specification, legacyPointer)
        }

        static func compatibleRecord(_ record: Data, lock: OfficialAPISpecificationLock) -> OfficialAPISpecification? {
            guard record.count > 65, record[record.startIndex + 64] == 0x0A,
                  let hash = String(data: record.prefix(64), encoding: .utf8) else { return nil }
            return compatible(bytes: Data(record.dropFirst(65)), hash: hash, lock: lock)
        }

        private static func compatible(bytes: Data, hash: String, lock: OfficialAPISpecificationLock) -> OfficialAPISpecification? {
            guard hash != lock.specSHA256, sha256(bytes) == hash, isOpenAPIDocument(bytes) else { return nil }
            return .init(bytes: bytes, sha256: hash, pinned: false, origin: .cache)
        }

        func age(of path: String) -> TimeInterval? {
            var info = stat()
            guard lstat(path, &info) == 0 else { return nil }
            return Date().timeIntervalSince1970 - TimeInterval(info.st_mtimespec.tv_sec)
        }

        /// A writer may have replaced the snapshot during the download. Touch only its timestamp.
        func deferRefresh(at path: String) {
            let descriptor = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard descriptor >= 0 else { return }
            defer { close(descriptor) }
            _ = futimes(descriptor, nil)
        }

        func publish(_ bytes: Data, sha256 hash: String, pinned: Bool) throws {
            let target = pinned ? pinnedFile : compatibleFile
            let contents = pinned ? bytes : Data((hash + "\n").utf8) + bytes
            do {
                try privateDirectory()
                try SecureLocalFile.publishPrivate(contents, at: target, replacingExisting: true)
            } catch {
                throw invalid("Could not write the Apple OpenAPI cache at \(target). Make \(directory) a private directory you own, or set PELLAR_OPENAPI_SPEC_PATH to a local copy of Apple's JSON.")
            }
        }

        private func file(_ path: String, maximumBytes: Int = OfficialAPIResources.maximumDecodedBytes) -> Data? {
            try? SecureLocalFile.readBoundedRegularFileIfPresent(at: path, maximumBytes: maximumBytes,
                requiresPrivateOwnership: true, subject: "Apple OpenAPI cache")
        }

        private func privateDirectory() throws {
            do { try ReleaseRecordArchive.directory(directory) }
            catch {
                let descriptor = open(directory, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard descriptor >= 0 else { throw error }
                defer { close(descriptor) }
                var info = stat()
                guard fstat(descriptor, &info) == 0, info.st_uid == geteuid(), fchmod(descriptor, 0o700) == 0 else { throw error }
                try ReleaseRecordArchive.directory(directory)
            }
        }
    }

    /// Structural minimum before fingerprints decide which operations are usable.
    package static func isOpenAPIDocument(_ data: Data) -> Bool {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (object["openapi"] as? String)?.hasPrefix("3.") == true,
              object["paths"] is [String: Any],
              ((object["info"] as? [String: Any])?["version"] as? String)?.isEmpty == false else { return false }
        return true
    }

    static func isDigest(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    static func readRegular(_ url: URL, maximumBytes: Int) throws -> Data {
        do {
            return try SecureLocalFile.readBoundedRegularFile(at: url.path, maximumBytes: maximumBytes, subject: "Official specification input")
        } catch { throw invalid("Official specification input must be an accessible bounded regular file: \(url.path)") }
    }
    static func sha256(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    static func invalid(_ message: String) -> OpsError { .init(code: .configurationError, message: message) }
}
