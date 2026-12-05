import AVFoundation
import PellarCore
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

public enum AssetLibraryPreparation {
    public static let maximumBatchBytes = 512 * 1_024 * 1_024
    /// Reads and decodes the same bounded byte snapshot that is hashed. Video
    /// metadata is inspected from a private snapshot, never a mutable source.
    public static func prepare(reference: AssetLibraryReference, selection: AssetLibraryPlan.Selection,
        mediaType: String, category: String, specID: String?, paths: [String]) async throws -> [AssetLibraryPlan.File] {
        guard ["IMAGE", "VIDEO"].contains(mediaType), !paths.isEmpty,
              Set(paths).count == paths.count else {
            throw OpsError(code: .usageError, message: "Prepare unique file paths with media type IMAGE or VIDEO.")
        }
        var result: [AssetLibraryPlan.File] = [], total = 0
        for path in paths {
            let bytes = try readBytes(path: path)
            total += bytes.count
            guard total <= maximumBatchBytes else {
                throw OpsError(code: .configurationError, message: "Prepared media batch exceeds the local 512 MiB snapshot limit.")
            }
            let metadata: AssetLibraryPlan.Metadata
            do { metadata = mediaType == "IMAGE" ? try image(bytes: bytes) : try await video(bytes: bytes, suffix: URL(fileURLWithPath: path).pathExtension) }
            catch let error as OpsError { throw error }
            catch { throw OpsError(code: .configurationError, message: "Media could not be decoded completely from its exact local snapshot.") }
            let sha = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            func candidate(_ id: String) -> AssetLibraryPlan.File {
                .init(id: mediaType.lowercased() + "-" + sha,
                    path: path, fileName: URL(fileURLWithPath: path).lastPathComponent, sha256: sha,
                    fileSize: bytes.count, mediaType: mediaType, category: category, specID: id,
                    metadata: metadata, selection: selection)
            }
            let file: AssetLibraryPlan.File
            if let specID {
                file = candidate(specID)
                try reference.validate(file: file, selection: selection)
            } else {
                let specs = AssetLibraryReference.objects(reference.attributes[mediaType == "IMAGE" ? "imageSpecs" : "videoSpecs"])
                let ids = Set(specs.compactMap { AssetLibraryReference.string($0["specId"]) }).sorted()
                let matches = ids.map(candidate).filter {
                    // The shared validator also enforces the exact feature,
                    // group mapping, format, alpha and size, not just pixels.
                    (try? reference.validate(file: $0, selection: selection)) != nil
                }
                guard matches.count == 1, let match = matches.first else {
                    throw OpsError(code: .usageError,
                        message: matches.isEmpty ? "No dynamic spec matches \(URL(fileURLWithPath: path).lastPathComponent) in the selected group."
                            : "Multiple dynamic specs match \(URL(fileURLWithPath: path).lastPathComponent); pass --spec-id to choose explicitly.",
                        details: ["matchingSpecIDs": .array(matches.map { .string($0.specID) })])
                }
                file = match
            }
            result.append(file)
        }
        guard Set(result.map(\.id)).count == result.count else {
            throw OpsError(code: .configurationError, message: "Duplicate media bytes must be uploaded once and reused across targets.")
        }
        return result
    }
    public static func sealedBytes(file: AssetLibraryPlan.File) throws -> Data {
        let bytes = try readBytes(path: file.path)
        guard bytes.count == file.fileSize,
              SHA256.hash(data: bytes).map({ String(format: "%02x", $0) }).joined() == file.sha256 else {
            throw OpsError(code: .integrityError, message: "Media bytes changed after preparation: \(file.fileName).")
        }
        return bytes
    }
    private static func readBytes(path: String) throws -> Data {
        guard path.hasPrefix("/"), URL(fileURLWithPath: path).standardized.path == path else {
            throw OpsError(code: .configurationError, message: "Media must be a nonempty regular file at an absolute normalized path.")
        }
        do {
            guard let bytes = try SecureLocalFile.readBoundedRegularFileIfPresent(at: path,
                maximumBytes: maximumBatchBytes, requiresPrivateOwnership: false, subject: "Asset Library media"), !bytes.isEmpty else {
                throw OpsError(code: .configurationError, message: "Media must be a nonempty regular file at an absolute normalized path.")
            }
            return bytes
        } catch let error as OpsError { throw error }
        catch { throw OpsError(code: .configurationError, message: "Media must be a bounded regular non-symlink file.") }
    }
    private static func image(bytes: Data) throws -> AssetLibraryPlan.Metadata {
        guard let source = CGImageSourceCreateWithData(bytes as CFData, nil),
              CGImageSourceGetCount(source) == 1, CGImageSourceGetStatus(source) == .statusComplete,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width <= 16_384, height <= 16_384,
              width * height <= 64 * 1_024 * 1_024,
              (properties[kCGImagePropertyOrientation] as? Int ?? 1) == 1,
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              let identifier = CGImageSourceGetType(source) as String?,
              let mime = UTType(identifier)?.preferredMIMEType else {
            throw OpsError(code: .configurationError, message: "Image must decode completely with standard orientation within the local pixel bound.")
        }
        return .init(width: width, height: height, mimeType: mime,
            alpha: ![.none, .noneSkipFirst, .noneSkipLast].contains(image.alphaInfo))
    }
    private static func video(bytes: Data, suffix: String) async throws -> AssetLibraryPlan.Metadata {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pellar-asset-video-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let snapshot = root.appendingPathComponent("snapshot").appendingPathExtension(suffix)
        try SecureLocalFile.writePrivate(bytes, to: snapshot.path)
        let asset = AVURLAsset(url: snapshot)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        guard tracks.count == 1, let track = tracks.first else {
            throw OpsError(code: .configurationError, message: "Video needs one decodable video track.")
        }
        let natural = try await track.load(.naturalSize)
        let transform = try await track.load(.preferredTransform)
        let size = natural.applying(transform)
        let fps = try await track.load(.nominalFrameRate)
        let duration = try await asset.load(.duration).seconds
        let audio = try await asset.loadTracks(withMediaType: .audio)
        let width = abs(size.width).rounded(), height = abs(size.height).rounded()
        guard width.isFinite, height.isFinite, width > 0, height > 0,
              width <= 16_384, height <= 16_384, width * height <= 64 * 1_024 * 1_024,
              fps.isFinite, fps > 0, duration.isFinite, duration > 0 else {
            throw OpsError(code: .configurationError, message: "Video metadata must be finite and positive within the local pixel bound.")
        }
        // Track metadata alone can survive a damaged mdat payload. Decode all
        // samples from this same private snapshot before accepting its digest.
        let reader = try AVAssetReader(asset: asset)
        let videoOutput = AVAssetReaderTrackOutput(track: track,
            outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        videoOutput.alwaysCopiesSampleData = false
        guard reader.canAdd(videoOutput) else { throw invalidVideo() }
        reader.add(videoOutput)
        var audioOutputs: [AVAssetReaderTrackOutput] = []
        for audioTrack in audio {
            let output = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 32,
                AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: true])
            output.alwaysCopiesSampleData = false
            guard reader.canAdd(output) else { throw invalidVideo() }
            reader.add(output); audioOutputs.append(output)
        }
        guard reader.startReading() else { throw invalidVideo() }
        defer { if reader.status == .reading { reader.cancelReading() } }
        var frameCount = 0
        while let sample = videoOutput.copyNextSampleBuffer() {
            try Task.checkCancellation()
            guard CMSampleBufferDataIsReady(sample), let pixel = CMSampleBufferGetImageBuffer(sample),
                  CVPixelBufferGetWidth(pixel) > 0, CVPixelBufferGetHeight(pixel) > 0 else { throw invalidVideo() }
            frameCount += 1
            guard frameCount <= 100_000 else {
                throw OpsError(code: .configurationError, message: "Video exceeds the local 100000 decoded-frame bound.")
            }
        }
        for output in audioOutputs {
            var count = 0
            while let sample = output.copyNextSampleBuffer() {
                try Task.checkCancellation()
                guard CMSampleBufferDataIsReady(sample), CMSampleBufferGetNumSamples(sample) > 0 else { throw invalidVideo() }
                count += 1
                guard count <= 100_000 else { throw invalidVideo() }
            }
            guard count > 0 else { throw invalidVideo() }
        }
        guard frameCount > 0, reader.status == .completed else { throw invalidVideo() }
        let mime: String
        // Container identity comes from bytes rather than the filename.
        guard bytes.count >= 12 else { throw OpsError(code: .configurationError, message: "Video container header is truncated.") }
        let box = String(data: bytes[4..<8], encoding: .ascii)
        let brand = String(data: bytes[8..<12], encoding: .ascii)
        if box == "ftyp", brand != "qt  " { mime = "video/mp4" }
        else if box == "ftyp" || ["moov", "mdat", "wide"].contains(box ?? "") { mime = "video/quicktime" }
        else { throw OpsError(code: .configurationError, message: "Video container format is unsupported by local preparation.") }
        return .init(width: Int(width), height: Int(height),
            mimeType: mime, durationSeconds: duration, framesPerSecond: Double(fps), hasAudio: !audio.isEmpty)
    }
    private static func invalidVideo() -> OpsError {
        .init(code: .configurationError, message: "Video and audio samples must decode completely from the sealed snapshot.")
    }
}
