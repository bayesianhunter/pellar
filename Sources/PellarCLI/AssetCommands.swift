import ArgumentParser
import PellarCore
import CryptoKit
import Darwin
import Foundation
import ImageIO

public struct AssetsCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "assets", abstract: "Prepare local App Store material before creating a release plan.",
        subcommands: [ScreenshotAssetsCommand.self]
    )
    @OptionGroup public var global: GlobalOptions
    public init() {}
}

public struct ScreenshotAssetsCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "screenshots", abstract: "Inspect and prepare local screenshot files; never upload.",
        subcommands: [PrepareScreenshotsCommand.self]
    )
    @OptionGroup public var global: GlobalOptions
    public init() {}
}

public struct PrepareScreenshotsCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "prepare",
        abstract: "Validate images and emit an ordered ScreenshotSet for a plan draft.",
        discussion: """
            No credentials or network calls. Supply accepted sizes from current Apple specifications \
            or observed assets; this command checks those sizes, not live ASC acceptance. \
            Repeat --file in storefront order. No files are modified. See guide --topic screenshots.
            """
    )
    @OptionGroup public var global: GlobalOptions
    @Option(name: .customLong("locale"), help: "Exact App Store localization, for example en-US.")
    public var locale: String
    @Option(name: .customLong("display-type"), help: "Explicit ASC screenshotDisplayType; never inferred from pixels.")
    public var displayType: String
    @Option(name: .customLong("file"), help: "Repeatable absolute normalized image path, in display order.")
    public var files: [String] = []
    @Option(name: .customLong("expected-size"), help: "Repeatable accepted WIDTHxHEIGHT, independently verified for the intended slot.")
    public var expectedSizes: [String] = []
    public init() {}

    public func run() throws {
        let prepared = try ScreenshotPreparation.prepare(
            locale: locale, displayType: displayType, files: files, expectedSizes: expectedSizes
        )
        let context = OpsContext.current
        let data: [String: JSONValue] = [
            "screenshotSet": .object(try CanonicalJSON.object(from: prepared.intent)),
            "files": .array(prepared.inspections),
            "dimensionsMatchSuppliedSizes": .bool(true),
            "ascAcceptanceVerified": .bool(false),
            "nextAction": .string("add_to_new_plan_draft"),
            "nextCommand": .string("pellar guide --topic screenshots --json"),
        ]
        if context.mode.json {
            context.channels.out(EnvelopeEncoding.encode(.success(
                command: "\(context.toolName) assets screenshots prepare", data: data
            )))
        } else {
            context.channels.out("Prepared \(files.count) images for \(locale)/\(displayType). No upload performed. Use --json to obtain the plan fragment.")
        }
    }
}

/// Digests and image properties come from one bounded byte snapshot, so they always
/// describe the same file.
enum ScreenshotPreparation {
    struct Result {
        let intent: ReleasePlan.AppStoreIntent.ScreenshotSet
        let inspections: [JSONValue]
    }
    struct Size: Hashable {
        let width: Int
        let height: Int
    }
    static let maximumFileBytes = 32 * 1_024 * 1_024
    static let maximumPixels = 64 * 1_024 * 1_024

    static func prepare(
        locale: String, displayType: String, files: [String], expectedSizes: [String]
    ) throws -> Result {
        for (name, value) in [("locale", locale), ("display-type", displayType)] {
            guard !value.isEmpty, value == value.trimmingCharacters(in: .whitespacesAndNewlines),
                  !value.contains("/"), !value.contains("\\"),
                  !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
                throw OpsError(code: .usageError, message: "--\(name) must be an exact nonempty identifier.")
            }
        }
        guard (1...10).contains(files.count) else {
            throw OpsError(code: .usageError, message: "Supply between one and ten --file values in display order.")
        }
        guard !expectedSizes.isEmpty else {
            throw OpsError(code: .usageError, message: "Supply --expected-size WIDTHxHEIGHT after checking the intended slot's requirements.")
        }
        let sizes = try Set(expectedSizes.map { text -> Size in
            let parts = text.split(separator: "x", omittingEmptySubsequences: false)
            guard parts.count == 2, let width = Int(parts[0]), let height = Int(parts[1]),
                  width > 0, height > 0, width <= 16_384, height <= 16_384,
                  width * height <= maximumPixels else {
                throw OpsError(code: .usageError, message: "Invalid --expected-size; use WIDTHxHEIGHT within the local 64-megapixel preparation limit.")
            }
            return .init(width: width, height: height)
        })
        var names = Set<String>()
        var paths = Set<String>()
        var planFiles: [ReleasePlan.AppStoreIntent.ScreenshotSet.File] = []
        var inspections: [JSONValue] = []
        for path in files {
            let url = URL(fileURLWithPath: path)
            guard path.hasPrefix("/"), url.standardized.path == path,
                  paths.insert(path).inserted, names.insert(url.lastPathComponent).inserted else {
                throw OpsError(code: .usageError, message: "Image paths must be absolute, normalized and unique, with unique filenames per set.")
            }
            let bytes = try read(path)
            guard let source = CGImageSourceCreateWithData(bytes as CFData, nil),
                  CGImageSourceGetCount(source) == 1,
                  let type = CGImageSourceGetType(source) as String?,
                  ["public.png", "public.jpeg"].contains(type),
                  CGImageSourceGetStatus(source) == .statusComplete,
                  let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let width = properties[kCGImagePropertyPixelWidth] as? Int,
                  let height = properties[kCGImagePropertyPixelHeight] as? Int else {
                throw OpsError(code: .configurationError, message: "\(url.lastPathComponent) must be a complete single PNG or JPEG image.")
            }
            let suffix = url.pathExtension.lowercased()
            guard (type == "public.png" && suffix == "png")
                    || (type == "public.jpeg" && ["jpg", "jpeg"].contains(suffix)) else {
                throw OpsError(code: .configurationError, message: "Image filename extension does not match encoded format: \(url.lastPathComponent).")
            }
            guard sizes.contains(.init(width: width, height: height)) else {
                throw OpsError(
                    code: .configurationError,
                    message: "\(url.lastPathComponent) is \(width)x\(height), outside the supplied accepted sizes.",
                    details: ["width": .int(width), "height": .int(height), "expectedSizes": .array(expectedSizes.map(JSONValue.string))]
                )
            }
            guard (properties[kCGImagePropertyOrientation] as? Int ?? 1) == 1,
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
                throw OpsError(code: .configurationError, message: "Image must decode with standard orientation: \(url.lastPathComponent).")
            }
            guard [.none, .noneSkipFirst, .noneSkipLast].contains(image.alphaInfo) else {
                throw OpsError(code: .configurationError, message: "App Store screenshots cannot contain an alpha channel: \(url.lastPathComponent).")
            }
            let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            planFiles.append(.init(fileName: url.lastPathComponent, path: path, sha256: digest))
            inspections.append(.object([
                "fileName": .string(url.lastPathComponent), "width": .int(width), "height": .int(height),
                "fileSize": .int(bytes.count), "format": .string(type), "sha256": .string(digest),
            ]))
        }
        return .init(
            intent: .init(locale: locale, displayType: displayType, files: planFiles),
            inspections: inspections
        )
    }

    private static func read(_ path: String) throws -> Data {
        let descriptor = Darwin.open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else {
            throw OpsError(code: .configurationError, message: "Image cannot be opened as a regular file without following a symlink: \(path).")
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG,
              metadata.st_size > 0, metadata.st_size <= maximumFileBytes else {
            throw OpsError(code: .configurationError, message: "Image must be a nonempty regular file within the local 32 MiB preparation limit.")
        }
        do {
            let data = try handle.read(upToCount: maximumFileBytes + 1) ?? Data()
            guard data.count == metadata.st_size, data.count <= maximumFileBytes else {
                throw OpsError(code: .configurationError, message: "Image size changed while preparing it.")
            }
            return data
        } catch let error as OpsError { throw error }
        catch { throw OpsError(code: .configurationError, message: "Image could not be read completely.") }
    }
}
