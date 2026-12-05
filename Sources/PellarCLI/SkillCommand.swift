import ArgumentParser
import Foundation
import PellarCore

public struct SkillCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "skill",
        abstract: "Locate the agent workflow skill shipped with this Pellar installation."
    )

    @OptionGroup public var global: GlobalOptions

    public init() {}

    public func run() throws {
        guard let executable = Bundle.main.executableURL,
              let skill = Self.locate(beside: executable) else {
            throw OpsError(code: .configurationError, message:
                "The bundled agent skill is missing. Use the complete Pellar distribution or its source checkout, then run pellar skill again.")
        }
        let context = OpsContext.current
        if context.mode.json {
            context.channels.out(EnvelopeEncoding.encode(.success(
                command: "pellar skill", data: ["path": .string(skill.path)]
            )))
        } else {
            context.channels.out(skill.path)
        }
    }

    static func locate(beside executable: URL) -> URL? {
        let directory = executable.resolvingSymlinksInPath().deletingLastPathComponent()
        var roots = [directory]
        if directory.lastPathComponent == "bin" {
            roots.append(directory.deletingLastPathComponent().appendingPathComponent("share/pellar"))
        }

        var ancestor = directory
        while ancestor.path != "/" {
            if ancestor.lastPathComponent == ".build" {
                let checkout = ancestor.deletingLastPathComponent()
                let manifest = checkout.appendingPathComponent("Package.swift")
                if (try? manifest.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
                    roots.append(checkout)
                }
                break
            }
            ancestor = ancestor.deletingLastPathComponent()
        }
        return roots.map { $0.appendingPathComponent("Skills/pellar/SKILL.md") }.first {
            (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        }
    }
}
