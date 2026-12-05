import Darwin
import Foundation
import PellarASC
@testable import PellarCLI
import PellarCore
import Testing

private enum MachineCommitResult: Equatable, Sendable {
    case committed(Bool)
    case rejected(String)
}

private func machineCommitResult(_ operation: () throws -> Bool) -> MachineCommitResult {
    do { return .committed(try operation()) }
    catch { return .rejected((error as? OpsError)?.code.rawValue ?? "unexpected_error") }
}

private final class MachineCommitResults: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [MachineCommitResult] = []
    func append(_ result: MachineCommitResult) { lock.withLock { stored.append(result) } }
    var values: [MachineCommitResult] { lock.withLock { stored } }
}

private struct MachineRaceEvidence: Sendable {
    let entered: Bool
    let lockHeld: Bool
    let secondStarted: Bool
    let finished: Bool
    let results: [MachineCommitResult]
}

private struct MachineStoreHome {
    let root: URL
    var path: String { root.appendingPathComponent("configuration/config.json").path }

    init() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("pellar-machine-store-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                               attributes: [.posixPermissions: 0o700])
        root = directory.resolvingSymlinksInPath()
    }

    func proposal(_ suffix: String) -> LocalConfiguration {
        var result = LocalConfiguration.empty
        result.registryDirectories = [root.appendingPathComponent(suffix).path]
        return result
    }

    func read() throws -> LocalConfiguration {
        guard let loaded = try LocalConfiguration.loadIfPresent(environment: ["PELLAR_CONFIG": path]) else {
            throw OpsError(code: .configurationError, message: "Missing synthetic configuration.")
        }
        return loaded.configuration
    }

    func write(_ bytes: Data, at file: String, mode: Int = 0o600) throws {
        try FileManager.default.createDirectory(at: URL(fileURLWithPath: file).deletingLastPathComponent(),
            withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try bytes.write(to: URL(fileURLWithPath: file))
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: file)
    }

    func metadata(_ file: String) throws -> stat {
        var value = stat()
        guard lstat(file, &value) == 0 else {
            throw OpsError(code: .configurationError, message: "Missing synthetic file metadata.")
        }
        return value
    }

    func cleanup() { try? FileManager.default.removeItem(at: root) }
}

@Suite("Machine configuration transactions")
struct MachineConfigurationStoreTests {
    @Test("concurrent proposals sharing an expected configuration serialize across parent aliases and unrelated environments")
    func concurrentProposalsRejectLostUpdate() async throws {
        let home = try MachineStoreHome(); defer { home.cleanup() }
        let baseline = LocalConfiguration.empty
        #expect(try baseline.commit(replacing: nil, at: home.path))
        let alias = home.root.appendingPathComponent("configuration-alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: URL(fileURLWithPath: home.path).deletingLastPathComponent())
        let aliasedPath = alias.appendingPathComponent("config.json").path
        let first = home.proposal("first")
        let evidence = await withCheckedContinuation { continuation in
            // Blocking coordination and flock contenders need independent threads, not executor capacity.
            Thread.detachNewThread {
                continuation.resume(returning: Self.compete(home: home, baseline: baseline, first: first, aliasedPath: aliasedPath))
            }
        }
        #expect(evidence.entered)
        #expect(evidence.lockHeld)
        #expect(evidence.secondStarted)
        #expect(evidence.finished)
        #expect(evidence.results.filter { $0 == .committed(true) }.count == 1)
        #expect(evidence.results.filter { $0 == .rejected("configuration_error") }.count == 1)
        #expect(try home.read() == first)
        #expect(!FileManager.default.fileExists(atPath: home.root.appendingPathComponent("unrelated-first.json").path))
        #expect(!FileManager.default.fileExists(atPath: home.root.appendingPathComponent("unrelated-second.json").path))
    }

    private static func compete(home: MachineStoreHome, baseline: LocalConfiguration,
                                first: LocalConfiguration, aliasedPath: String) -> MachineRaceEvidence {
        let second = home.proposal("second")
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let secondStarted = DispatchSemaphore(value: 0)
        let group = DispatchGroup(), results = MachineCommitResults()
        group.enter()
        Thread.detachNewThread {
            defer { group.leave() }
            let result = machineCommitResult {
                try ASCOverrides.$environment.withValue(["PELLAR_CONFIG": home.root.appendingPathComponent("unrelated-first.json").path]) {
                    try LocalConfiguration.$beforePublish.withValue({
                        entered.signal()
                        guard release.wait(timeout: .now() + 5) == .success else {
                            throw OpsError(code: .internalError, message: "Timed out releasing the first transaction.")
                        }
                    }) { try first.commit(replacing: baseline, at: home.path) }
                }
            }
            results.append(result)
        }
        let didEnter = entered.wait(timeout: .now() + 5) == .success
        let probe = open(home.path + ".lock", O_RDWR | O_CLOEXEC | O_NOFOLLOW)
        var lockHeld = false
        if probe >= 0 {
            let acquired = flock(probe, LOCK_EX | LOCK_NB)
            let failure = errno
            lockHeld = acquired == -1 && failure == EWOULDBLOCK
            if acquired == 0 { flock(probe, LOCK_UN) }
            close(probe)
        }
        group.enter()
        Thread.detachNewThread {
            defer { group.leave() }
            secondStarted.signal()
            results.append(machineCommitResult {
                try ASCOverrides.$environment.withValue(["PELLAR_CONFIG": home.root.appendingPathComponent("unrelated-second.json").path]) {
                    try second.commit(replacing: baseline, at: aliasedPath)
                }
            })
        }
        let didStartSecond = secondStarted.wait(timeout: .now() + 5) == .success
        release.signal()
        return .init(entered: didEnter, lockHeld: lockHeld, secondStarted: didStartSecond,
                     finished: group.wait(timeout: .now() + 10) == .success, results: results.values)
    }

    @Test("a completed external update rejects a stale proposal without changing the updated file")
    func externalUpdateIsNotOverwritten() throws {
        let home = try MachineStoreHome(); defer { home.cleanup() }
        let baseline = LocalConfiguration.empty
        _ = try baseline.commit(replacing: nil, at: home.path)
        let external = home.proposal("external")
        let bytes = try CanonicalJSON.data(for: external.jsonValue)
        try home.write(bytes, at: home.path)
        let error = #expect(throws: OpsError.self) {
            try home.proposal("stale").commit(replacing: baseline, at: home.path)
        }
        #expect(error?.code == .configurationError && error?.message.contains("changed") == true)
        #expect(try Data(contentsOf: URL(fileURLWithPath: home.path)) == bytes)
        #expect(try home.read() == external)
    }

    @Test("an idempotent transaction preserves file bytes, inode and modification time")
    func noOpDoesNotRewrite() throws {
        let home = try MachineStoreHome(); defer { home.cleanup() }
        let proposed = home.proposal("existing")
        #expect(try proposed.commit(replacing: nil, at: home.path))
        let before = try home.metadata(home.path)
        let bytes = try Data(contentsOf: URL(fileURLWithPath: home.path))
        #expect(try !proposed.commit(replacing: proposed, at: home.path))
        let after = try home.metadata(home.path)
        #expect(before.st_ino == after.st_ino)
        #expect(before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec && before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec)
        #expect(try Data(contentsOf: URL(fileURLWithPath: home.path)) == bytes)
        #expect(after.st_mode & 0o777 == 0o600)
        #expect(try home.metadata(URL(fileURLWithPath: home.path).deletingLastPathComponent().path).st_mode & 0o777 == 0o700)
        #expect(try home.metadata(home.path + ".lock").st_mode & 0o777 == 0o600)
    }

    enum UnsafeInput: String, CaseIterable, Sendable {
        case malformed, unsupported, directory, symlink, exposedFile, exposedLock, symlinkLock
    }

    @Test("unsupported and unsafe existing inputs are refused without repairing or replacing them", arguments: UnsafeInput.allCases)
    func unsafeInputsAreRejected(input: UnsafeInput) throws {
        let home = try MachineStoreHome(); defer { home.cleanup() }
        let bytes = try CanonicalJSON.data(for: LocalConfiguration.empty.jsonValue)
        let other = home.root.appendingPathComponent("untouched.json").path
        switch input {
        case .malformed: try home.write(Data("{".utf8), at: home.path)
        case .unsupported: try home.write(Data(#"{"schemaVersion":"pellar/unsupported"}"#.utf8), at: home.path)
        case .directory: try FileManager.default.createDirectory(atPath: home.path, withIntermediateDirectories: true)
        case .symlink:
            try home.write(bytes, at: other)
            try FileManager.default.createDirectory(at: URL(fileURLWithPath: home.path).deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(atPath: home.path, withDestinationPath: other)
        case .exposedFile: try home.write(bytes, at: home.path, mode: 0o644)
        case .exposedLock: try home.write(Data(), at: home.path + ".lock", mode: 0o644)
        case .symlinkLock:
            try home.write(bytes, at: other)
            try FileManager.default.createDirectory(at: URL(fileURLWithPath: home.path).deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(atPath: home.path + ".lock", withDestinationPath: other)
        }
        let error = #expect(throws: OpsError.self) {
            try home.proposal("replacement").commit(replacing: nil, at: home.path)
        }
        #expect(error?.code == .configurationError)
        switch input {
        case .malformed: #expect(try Data(contentsOf: URL(fileURLWithPath: home.path)) == Data("{".utf8))
        case .unsupported: #expect(try Data(contentsOf: URL(fileURLWithPath: home.path)) == Data(#"{"schemaVersion":"pellar/unsupported"}"#.utf8))
        case .directory: #expect(try home.metadata(home.path).st_mode & S_IFMT == S_IFDIR)
        case .symlink, .symlinkLock:
            let path = input == .symlink ? home.path : home.path + ".lock"
            #expect(try home.metadata(path).st_mode & S_IFMT == S_IFLNK)
            #expect(try Data(contentsOf: URL(fileURLWithPath: other)) == bytes)
        case .exposedFile:
            #expect(try home.metadata(home.path).st_mode & 0o777 == 0o644)
            #expect(try Data(contentsOf: URL(fileURLWithPath: home.path)) == bytes)
        case .exposedLock:
            #expect(try home.metadata(home.path + ".lock").st_mode & 0o777 == 0o644)
            #expect(!FileManager.default.fileExists(atPath: home.path))
        }
    }
}
