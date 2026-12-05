import ArgumentParser
import PellarCore
import Foundation

/// Isolates ArgumentParser's underscored help-serialization API, pinned in Package.swift;
/// its representation is never our public JSON contract.
enum CommandCatalog {
    struct Surface: Decodable {
        let serializationVersion: Int
        let command: Command
    }

    struct Command: Decodable {
        let commandName: String
        let abstract: String?
        let discussion: String?
        let shouldDisplay: Bool?
        let subcommands: [Command]?
        let arguments: [Parameter]?

        var children: [Command] { (subcommands ?? []).filter { $0.shouldDisplay != false } }
    }

    struct Parameter: Decodable {
        struct Name: Decodable {
            let kind: String
            let name: String
            var flag: String { (kind == "long" ? "--" : "-") + name }
        }
        let kind: String
        let shouldDisplay: Bool?
        let isOptional: Bool
        let isRepeating: Bool
        let names: [Name]?
        let valueName: String?
        let defaultValue: String?
        let allValues: [String]?
        let abstract: String?

        var json: JSONValue {
            .object([
                "kind": .string(kind),
                "names": .array((names ?? []).map { .string($0.flag) }),
                "valueName": valueName.map(JSONValue.string) ?? .null,
                "required": .bool(!isOptional),
                "repeating": .bool(isRepeating),
                "defaultValue": defaultValue.map(JSONValue.string) ?? .null,
                "allowedValues": .array((allValues ?? []).map(JSONValue.string)),
                "description": .string(abstract ?? ""),
            ])
        }
    }

    static func load(root: ParsableCommand.Type) throws -> Command {
        do {
            let surface = try JSONDecoder().decode(
                Surface.self, from: Data(root._dumpHelp().utf8)
            )
            guard surface.serializationVersion == 0 else {
                throw OpsError(code: .internalError, message: "Unsupported command metadata version.")
            }
            return surface.command
        } catch {
            throw OpsError(
                code: .internalError,
                message: "Command metadata could not be decoded; use --help and report this tool version."
            )
        }
    }

    static func resolve(_ components: [String], in root: Command) throws -> Command {
        var target = root
        for component in components {
            guard let next = target.children.first(where: { $0.commandName == component }) else {
                throw OpsError(
                    code: .usageError,
                    message: "Unknown command path: \(components.joined(separator: " ")).",
                    details: ["available": .array(target.children.map { .string($0.commandName) })]
                )
            }
            target = next
        }
        return target
    }

    static func summaries(_ root: Command, prefix: [String] = []) -> [JSONValue] {
        root.children.flatMap { child -> [JSONValue] in
            let path = prefix + [child.commandName]
            return [summary(child, path: path)] + summaries(child, prefix: path)
        }
    }

    static func summary(_ command: Command, path: [String]) -> JSONValue {
        .object([
            "path": .string(path.joined(separator: " ")),
            "description": .string(command.abstract ?? ""),
            "hasSubcommands": .bool(!command.children.isEmpty),
        ])
    }
}

public struct CommandsCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "commands",
        abstract: "Discover commands and their actual parameters without credentials.",
        discussion: "Start with commands; use --path 'plan create' for parameters or --search screenshot to find a capability."
    )

    @OptionGroup public var global: GlobalOptions
    @Option(name: .customLong("path"), help: "Space-separated command path, without the executable name.")
    public var path: String?
    @Option(name: .customLong("search"), help: "Search command paths and descriptions.")
    public var search: String?
    @Flag(name: .customLong("all"), help: "List all command paths, without expanding every parameter.")
    public var all = false

    public init() {}

    public func run() throws {
        guard [path != nil, search != nil, all].filter({ $0 }).count <= 1 else {
            throw OpsError(code: .usageError, message: "Use one of --path, --search, or --all.")
        }
        let context = OpsContext.current
        let root = try CommandCatalog.load(root: PellarCommand.self)
        var data: [String: JSONValue] = [
            "schemaVersion": .string("1.0.0"), "tool": .string(context.toolName),
        ]
        if all || search != nil {
            let query = search?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard query != "" else {
                throw OpsError(code: .usageError, message: "--search must not be empty.")
            }
            data["commands"] = .array(CommandCatalog.summaries(root).filter { value in
                guard let query, case .object(let row) = value,
                      case .string(let path)? = row["path"],
                      case .string(let description)? = row["description"] else { return true }
                return (path + " " + description).lowercased().contains(query)
            })
        } else {
            let components = path?.split(whereSeparator: \.isWhitespace).map(String.init) ?? []
            let target = try CommandCatalog.resolve(components, in: root)
            data["path"] = .string(components.joined(separator: " "))
            data["description"] = .string(target.abstract ?? "")
            data["discussion"] = .string(target.discussion ?? "")
            data["parameters"] = .array(
                (target.arguments ?? []).filter { $0.shouldDisplay != false }.map(\.json)
            )
            data["commands"] = .array(target.children.map {
                CommandCatalog.summary($0, path: components + [$0.commandName])
            })
        }
        if context.mode.json {
            context.channels.out(EnvelopeEncoding.encode(.success(
                command: "\(context.toolName) commands", data: data
            )))
        } else {
            let bytes = try JSONEncoder().encode(JSONValue.object(data))
            context.channels.out(String(decoding: bytes, as: UTF8.self))
        }
    }
}
