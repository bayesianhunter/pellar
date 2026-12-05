import Foundation

public enum DevelopmentChecks {
    public static func run(root: URL) throws {
        let required = ["Package.swift", "Sources/PellarCore", "Sources/PellarASC", "Sources/PellarExecution", "Sources/PellarCLI", "Tests", "bin/pellar", "Skills/pellar/SKILL.md", "Tests/PellarCoreTests/Fixtures/pellar-release-plan-draft.json"]
        for name in required { try DevelopmentIO.require(FileManager.default.fileExists(atPath: root.appendingPathComponent(name).path), "Missing required path: \(name)") }
        let package = String(decoding: try DevelopmentIO.read(root.appendingPathComponent("Package.swift")), as: UTF8.self)
        try DevelopmentIO.require(package.contains("name: \"Pellar\""), "Unexpected package identity")
        let directories = ["docs", "Skills", "Examples", "Vendor"]
        var documents = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).filter { $0.pathExtension == "md" }
        for directory in directories { documents += try DevelopmentIO.files(root.appendingPathComponent(directory)).filter { $0.pathExtension == "md" } }
        for document in documents {
            let text = String(decoding: try DevelopmentIO.read(document), as: UTF8.self)
            for target in try DevelopmentIO.matches(#"\]\(([^)#:\s]+)(?:#[^)]*)?\)"#, text) {
                try DevelopmentIO.require(FileManager.default.fileExists(atPath: document.deletingLastPathComponent().appendingPathComponent(target).path), "Broken documentation link: \(document.lastPathComponent): \(target)")
            }
        }
    }
}
