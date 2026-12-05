import Foundation
import PellarCore
import Subprocess

/// Secret output bypasses command logging and is never included in an error.
public actor KeychainSecretReader {
    public typealias Loader = @Sendable (_ service: String, _ account: String) async throws -> Data
    public static let shared = KeychainSecretReader()
    private struct Locator: Hashable { let service: String; let account: String }
    private let loader: Loader
    private var reads: [Locator: Task<Data, any Error>] = [:]

    public init(loader: @escaping Loader = KeychainSecretReader.loadSystem) {
        self.loader = loader
    }

    public func read(service: String, account: String) async throws -> Data {
        try Task.checkCancellation()
        guard !service.isEmpty, !account.isEmpty,
              !service.contains("\0"), !account.contains("\0") else { throw Self.failed() }
        let locator = Locator(service: service, account: account)
        let task: Task<Data, any Error>
        if let existing = reads[locator] {
            task = existing
        } else {
            let loader = self.loader
            task = Task { try await loader(service, account) }
            reads[locator] = task
        }
        // A denied read is retained too: polling must not repeatedly ask for the same permission.
        do {
            return try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
        } catch is CancellationError {
            // A cancelled lookup is not an answer; a later caller may ask again.
            if reads[locator] == task { reads[locator] = nil }
            throw CancellationError()
        }
    }

    static func arguments(service: String, account: String) -> [String] {
        ["find-generic-password", "-s", service, "-a", account, "-g"]
    }

    /// `-w` prints unmarked hex for non-ASCII bytes, indistinguishable from a
    /// hex-looking value; `-g` marks hex with `0x`, so only it is exact.
    static func payload(_ diagnostics: Data) throws -> Data {
        let prefix = Array("password: ".utf8)
        guard let line = diagnostics.split(separator: 10).map(Array.init)
            .first(where: { $0.starts(with: prefix) }) else { throw failed() }
        let rest = line.dropFirst(prefix.count)
        var value: [UInt8] = []
        if rest.starts(with: Array("0x".utf8)) {
            let digits = Array(rest.dropFirst(2).prefix { $0 != 32 })
            guard digits.count % 2 == 0 else { throw failed() }
            for index in stride(from: 0, to: digits.count, by: 2) {
                guard let high = hexValue(digits[index]), let low = hexValue(digits[index + 1]) else { throw failed() }
                value.append(high << 4 | low)
            }
        } else if rest.count >= 2, rest.first == 34, rest.last == 34 {
            value = Array(rest.dropFirst().dropLast())
        } else {
            throw failed()
        }
        guard !value.isEmpty, value.count <= 65_536 else { throw failed() }
        return Data(value)
    }

    private static func hexValue(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 48...57: byte - 48
        case 65...70: byte - 55
        case 97...102: byte - 87
        default: nil
        }
    }

    public static func loadSystem(service: String, account: String) async throws -> Data {
        do {
            return try await withThrowingTaskGroup(of: Data.self) { group in
                group.addTask {
                    var platform = PlatformOptions()
                    platform.createSession = true
                    platform.teardownSequence = [
                        .gracefulShutDown(toProcessGroup: true, allowedDurationToNextStep: .seconds(1))
                    ]
                    let result = try await Subprocess.run(
                        .path("/usr/bin/security"),
                        arguments: Arguments(arguments(service: service, account: account)),
                        environment: .custom(["PATH": "/usr/bin:/bin"]),
                        platformOptions: platform,
                        input: .none,
                        output: .discarded,
                        // `-g` writes only the password line here; its hex form can double the size.
                        error: .data(limit: 400_000)
                    )
                    guard case .exited(0) = result.terminationStatus else { throw failed() }
                    return try payload(result.standardError)
                }
                group.addTask {
                    try await Task.sleep(for: .seconds(120))
                    throw failed()
                }
                defer { group.cancelAll() }
                guard let value = try await group.next() else { throw failed() }
                return value
            }
        } catch {
            if Task.isCancelled || error is CancellationError { throw CancellationError() }
            throw failed()
        }
    }

    private static func failed() -> OpsError {
        .init(code: .configurationError,
              message: "The named Keychain credential could not be read; access was denied, timed out, or returned an invalid payload.")
    }
}
