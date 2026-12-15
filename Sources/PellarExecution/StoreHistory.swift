import CryptoKit
import Foundation
import PellarCore

package struct StoreHistory {
    package let market: StoreMarket
    package let root: URL
    private var directory: URL {
        root.appendingPathComponent(market.appID).appendingPathComponent(market.country)
    }

    package init(market: StoreMarket, root: String) throws {
        guard !root.isEmpty else { throw OpsError(code: .usageError, message: "Choose a private history directory.") }
        self.market = market
        self.root = URL(fileURLWithPath: root).standardizedFileURL
    }

    package func checkAssessmentDestination(_ url: URL) throws {
        if url.deletingLastPathComponent().resolvingSymlinksInPath().path == directory.resolvingSymlinksInPath().path {
            throw OpsError(code: .usageError, message: "Save assessments outside the observation directory for this app and country.")
        }
    }

    private func checkPath() throws {
        for url in [root, directory.deletingLastPathComponent(), directory] {
            if (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) != nil {
                throw OpsError(code: .integrityError, message: "Store history directories cannot be symbolic links.")
            }
        }
    }

    private static func fileName(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() + ".json"
    }

    package func save(_ observation: StoreObservation) throws -> String {
        try checkPath()
        let bytes = try CanonicalJSON.data(for: observation)
        guard observation.valid(for: market), bytes.count <= 8 * 1024 * 1024 else {
            throw OpsError(code: .integrityError, message: "Invalid or oversized store observation.")
        }
        let path = directory.appendingPathComponent(Self.fileName(bytes)).path
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            if try !SecureLocalFile.publishPrivate(bytes, at: path, replacingExisting: false) {
                guard try Self.read(path) == bytes else { throw SecureLocalFile.Error("Observation conflict.") }
            }
        } catch { throw OpsError(code: .configurationError, message: "Cannot safely save store observation. Check the history directory.") }
        return path
    }

    private static func read(_ path: String) throws -> Data {
        try SecureLocalFile.readBoundedRegularFile(at: path, maximumBytes: 8 * 1024 * 1024,
            requiresPrivateOwnership: true, subject: "Store observation")
    }

    /// An empty or absent history is empty; anything present must load.
    package func loadIfPresent() throws -> [(path: String, observation: StoreObservation)] {
        try load(allowEmpty: true)
    }

    package func load() throws -> [(path: String, observation: StoreObservation)] {
        try load(allowEmpty: false)
    }

    private func load(allowEmpty: Bool) throws -> [(path: String, observation: StoreObservation)] {
        try checkPath()
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.hasSuffix(".json") }
        } catch CocoaError.fileReadNoSuchFile {
            names = []
        } catch {
            throw OpsError(code: .configurationError, message: "Cannot list the store history. Check the directory and its permissions.")
        }
        guard allowEmpty || !names.isEmpty else {
            throw OpsError(code: .configurationError, message: "No readable history for this app and country. Run aso observe, aso popularity or aso listing first.")
        }
        var total = 0
        return try names.sorted().map { name in
            let path = directory.appendingPathComponent(name).path
            guard let bytes = try? Self.read(path), Self.fileName(bytes) == name,
                  let observation = try? JSONDecoder().decode(StoreObservation.self, from: bytes),
                  observation.valid(for: market) else {
                throw OpsError(code: .integrityError, message: "Invalid store history. Check schema, app, country, digest and private file permissions.",
                               details: ["path": .string(path)])
            }
            total += bytes.count
            guard total <= 128 * 1024 * 1024 else {
                throw OpsError(code: .configurationError, message: "Select a smaller history of at most 128 MiB.")
            }
            return (path, observation)
        }.sorted { $0.observation.capturedAt < $1.observation.capturedAt }
    }
}
