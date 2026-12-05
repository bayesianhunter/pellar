import PellarCore
import CryptoKit
import Foundation

/// Checksums for App Store asset uploads; the two digests are not interchangeable.
///
/// - `sha256` is ours: the plan seals it, so a file swapped after confirmation
///   invalidates the grant.
/// - `of(path:)` is Apple's `sourceFileChecksum`, the MD5 of the source asset
///   sent on commit so App Store Connect can verify the reassembled parts.
///   Build upload commits carry no checksum, so that path is no model here.
///
/// A commit is not success: the caller reads the stored checksum and delivery
/// state back and accepts only matching, `COMPLETE` assets.
public enum AppStoreScreenshotChecksum {
    private static func hexadecimal<C: Sequence>(_ bytes: C) -> String where C.Element == UInt8 {
        bytes.map { String(format: "%02x", $0) }.joined()
    }

    /// Streamed rather than loaded whole: screenshot sets run to tens of
    /// megabytes and this also runs inside the pre-delete preflight, where
    /// every planned file is hashed before anything is destroyed.
    private static func digest<H: HashFunction>(
        path: String, into hasher: inout H
    ) throws {
        let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
        defer { try? handle.close() }
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
    }

    /// Apple's `sourceFileChecksum`.
    public static func of(path: String) throws -> String {
        var hasher = Insecure.MD5()
        try digest(path: path, into: &hasher)
        return hexadecimal(hasher.finalize())
    }

    /// The same checksum over already-sealed bytes. Screenshot sync uses this
    /// after opening a file once, so the bytes checked against the plan are the
    /// exact bytes sent to Apple's upload URL.
    public static func of(data: Data) -> String {
        hexadecimal(Insecure.MD5.hash(data: data))
    }

    /// The digest the plan seals, so the bytes cannot change after confirmation.
    public static func sha256(path: String) throws -> String {
        var hasher = SHA256()
        try digest(path: path, into: &hasher)
        return hexadecimal(hasher.finalize())
    }

    /// The plan-sealing digest over already-sealed bytes.
    public static func sha256(data: Data) -> String {
        hexadecimal(SHA256.hash(data: data))
    }
}
